//! Lightweight background sync library for mobile push notifications.
//!
//! Shared by:
//! - iOS `UNNotificationServiceExtension` (strict ~24 MB RAM limit, 30s timeout)
//! - Android `FirebaseMessagingService` (high-priority FCM Data Message wakeup)
//!
//! Deliberately excludes `tauri` and `tantivy`. Newly synced messages are written
//! directly into the shared WAL SQLite database and flagged in `search_pending`,
//! so the main app automatically indexes them on next foreground launch via
//! `recover_pending_search_operations`.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::time::Duration;

use pebble_core::{
    new_id, now_timestamp, Account, Folder, FolderRole, FolderType, KanbanCard, Message,
    PebbleError, ProviderType, Result,
};
use pebble_crypto::CryptoService;
use pebble_mail::parser::parse_raw_email;
use pebble_mail::{
    ConnectionSecurity, GmailProvider, ImapConfig, ImapProvider, OutlookProvider, Pop3Config,
    Pop3Provider, ProxyConfig,
};
use pebble_rules::types::RuleAction;
use pebble_rules::RuleEngine;
use pebble_store::Store;
use serde::{Deserialize, Serialize};
use tracing::warn;

const ACCOUNT_AUTH_DATA_PURPOSE: &str = "accounts.auth_data";
const MAX_NSE_FETCH_MESSAGES: u32 = 5;
const DEFAULT_WAKEUP_TIMEOUT_SECS: u64 = 20;

#[derive(Debug, Clone)]
pub struct WakeupSyncRequest {
    pub data_dir: PathBuf,
    pub dek_hex: String,
    pub account_id: String,
    pub cursor_hint: Option<String>,
    pub timeout_secs: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WakeupSyncResult {
    pub ok: bool,
    pub should_notify: bool,
    pub account_id: String,
    pub message_id: Option<String>,
    pub sender_name: Option<String>,
    pub sender_address: Option<String>,
    pub subject: Option<String>,
    pub snippet: Option<String>,
    pub new_count: u32,
    pub total_unread: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

impl WakeupSyncResult {
    fn error_result(account_id: &str, err: impl std::fmt::Display) -> Self {
        Self {
            ok: false,
            should_notify: false,
            account_id: account_id.to_string(),
            message_id: None,
            sender_name: None,
            sender_address: None,
            subject: None,
            snippet: None,
            new_count: 0,
            total_unread: 0,
            error: Some(err.to_string()),
        }
    }
}

#[derive(Debug, Deserialize)]
struct StoredImapBlob {
    imap: StoredMailNode,
}

#[derive(Debug, Deserialize)]
struct StoredMailNode {
    host: String,
    port: u16,
    username: String,
    #[serde(default)]
    password: String,
    #[serde(default)]
    security: Option<ConnectionSecurity>,
    #[serde(default)]
    use_tls: Option<bool>,
    #[serde(default)]
    accept_invalid_certs: bool,
    #[serde(default)]
    proxy: Option<ProxyConfig>,
}

impl StoredMailNode {
    fn resolved_security(&self) -> ConnectionSecurity {
        self.security.clone().unwrap_or(match self.use_tls {
            Some(false) => ConnectionSecurity::Plain,
            _ => ConnectionSecurity::Tls,
        })
    }
}

#[derive(Debug, Deserialize)]
struct StoredOAuthBlob {
    access_token: String,
    #[serde(default)]
    proxy: Option<pebble_core::HttpProxyConfig>,
}

fn ensure_inbox_folder(store: &Store, account: &Account) -> Result<Folder> {
    if let Some(inbox) = store.find_folder_by_role(&account.id, FolderRole::Inbox)? {
        return Ok(inbox);
    }
    let remote_id = match account.provider {
        ProviderType::Gmail => "INBOX".to_string(),
        ProviderType::Outlook => "inbox".to_string(),
        ProviderType::Imap | ProviderType::Pop3 => "INBOX".to_string(),
    };
    let folder = Folder {
        id: new_id(),
        account_id: account.id.clone(),
        remote_id,
        name: "INBOX".to_string(),
        folder_type: FolderType::Folder,
        role: Some(FolderRole::Inbox),
        parent_id: None,
        color: None,
        is_system: true,
        sort_order: 0,
    };
    let id = store.insert_folder(&folder)?;
    Ok(Folder { id, ..folder })
}

fn load_decrypted_auth_blob(
    store: &Store,
    crypto: &CryptoService,
    account_id: &str,
) -> Result<Vec<u8>> {
    let encrypted = store.get_auth_data(account_id)?.ok_or_else(|| {
        PebbleError::Auth(format!("No stored auth_data for account {account_id}"))
    })?;
    crypto.decrypt_for(ACCOUNT_AUTH_DATA_PURPOSE, account_id, &encrypted)
}

async fn fetch_recent_imap(
    store: &Store,
    account: &Account,
    inbox: &Folder,
    auth_bytes: &[u8],
) -> Result<Vec<Message>> {
    let parsed: StoredImapBlob = serde_json::from_slice(auth_bytes)
        .map_err(|e| PebbleError::Auth(format!("Invalid IMAP auth blob: {e}")))?;
    let cfg = ImapConfig {
        host: parsed.imap.host.clone(),
        port: parsed.imap.port,
        username: parsed.imap.username.clone(),
        password: parsed.imap.password.clone(),
        security: parsed.imap.resolved_security(),
        accept_invalid_certs: parsed.imap.accept_invalid_certs,
        proxy: parsed.imap.proxy.clone(),
    };
    let since_uid = store
        .get_max_remote_id(&account.id, &inbox.id)?
        .and_then(|v| v.parse::<u32>().ok());
    let provider = ImapProvider::new(cfg);
    provider.connect().await?;
    let raw_messages = provider
        .fetch_messages_raw(&inbox.remote_id, since_uid, MAX_NSE_FETCH_MESSAGES)
        .await;
    let _ = provider.disconnect().await;
    let raw_messages = raw_messages?;

    let now = now_timestamp();
    let mut new_messages = Vec::new();
    for (uid, raw) in raw_messages {
        let remote_id = uid.to_string();
        if store.has_message_by_remote_id(&account.id, &remote_id)? {
            continue;
        }
        let parsed_mail = match parse_raw_email(&raw) {
            Ok(m) => m,
            Err(err) => {
                warn!("NSE failed to parse IMAP UID {uid}: {err}");
                continue;
            }
        };
        let msg = Message {
            id: new_id(),
            account_id: account.id.clone(),
            remote_id,
            message_id_header: parsed_mail.message_id_header,
            in_reply_to: parsed_mail.in_reply_to,
            references_header: parsed_mail.references_header,
            thread_id: None,
            subject: parsed_mail.subject,
            snippet: parsed_mail.snippet,
            from_address: parsed_mail.from_address,
            from_name: parsed_mail.from_name,
            to_list: parsed_mail.to_list,
            cc_list: parsed_mail.cc_list,
            bcc_list: parsed_mail.bcc_list,
            body_text: parsed_mail.body_text,
            body_html_raw: parsed_mail.body_html,
            has_attachments: parsed_mail.has_attachments,
            is_read: false,
            is_starred: false,
            is_draft: false,
            date: parsed_mail.date,
            remote_version: None,
            is_deleted: false,
            deleted_at: None,
            created_at: now,
            updated_at: now,
        };
        new_messages.push(msg);
    }
    Ok(new_messages)
}

async fn fetch_recent_gmail(
    store: &Store,
    account: &Account,
    auth_bytes: &[u8],
) -> Result<Vec<Message>> {
    let oauth: StoredOAuthBlob = serde_json::from_slice(auth_bytes)
        .map_err(|e| PebbleError::Auth(format!("Invalid Gmail auth blob: {e}")))?;
    let provider = GmailProvider::new_with_proxy(oauth.access_token, oauth.proxy)?;
    let (refs, _) = provider
        .list_message_ids("INBOX", MAX_NSE_FETCH_MESSAGES, None)
        .await?;
    let mut new_messages = Vec::new();
    for item in refs {
        if store.has_message_by_remote_id(&account.id, &item.id)? {
            continue;
        }
        match provider.fetch_full_message(&item.id, &account.id).await {
            Ok(msg) => new_messages.push(msg),
            Err(err) => warn!("NSE failed to fetch Gmail message {}: {err}", item.id),
        }
    }
    Ok(new_messages)
}

async fn fetch_recent_outlook(
    store: &Store,
    account: &Account,
    inbox: &Folder,
    auth_bytes: &[u8],
) -> Result<Vec<Message>> {
    let oauth: StoredOAuthBlob = serde_json::from_slice(auth_bytes)
        .map_err(|e| PebbleError::Auth(format!("Invalid Outlook auth blob: {e}")))?;
    let provider =
        OutlookProvider::new_with_proxy(oauth.access_token, account.id.clone(), oauth.proxy)?;
    let page = provider
        .fetch_messages_page(&inbox.remote_id, MAX_NSE_FETCH_MESSAGES, None)
        .await?;
    let mut new_messages = Vec::new();
    for msg in page.messages {
        if store.has_message_by_remote_id(&account.id, &msg.remote_id)? {
            continue;
        }
        new_messages.push(msg);
    }
    Ok(new_messages)
}

async fn fetch_recent_pop3(
    store: &Store,
    account: &Account,
    auth_bytes: &[u8],
) -> Result<Vec<Message>> {
    let cfg: Pop3Config = serde_json::from_slice(auth_bytes)
        .map_err(|e| PebbleError::Auth(format!("Invalid POP3 auth blob: {e}")))?;
    let provider = Pop3Provider::new(cfg);
    let (_, retrieved) = provider
        .list_and_retrieve_selected(|refs| {
            let mut chosen = Vec::new();
            for item in refs.iter().rev() {
                if chosen.len() >= MAX_NSE_FETCH_MESSAGES as usize {
                    break;
                }
                if !store.has_message_by_remote_id(&account.id, &item.uid)? {
                    chosen.push(item.clone());
                }
            }
            Ok(chosen)
        })
        .await?;
    let now = now_timestamp();
    let mut new_messages = Vec::new();
    for (item, raw) in retrieved {
        let parsed = match parse_raw_email(&raw) {
            Ok(m) => m,
            Err(err) => {
                warn!("NSE failed to parse POP3 message {}: {err}", item.number);
                continue;
            }
        };
        new_messages.push(Message {
            id: new_id(),
            account_id: account.id.clone(),
            remote_id: item.uid,
            message_id_header: parsed.message_id_header,
            in_reply_to: parsed.in_reply_to,
            references_header: parsed.references_header,
            thread_id: None,
            subject: parsed.subject,
            snippet: parsed.snippet,
            from_address: parsed.from_address,
            from_name: parsed.from_name,
            to_list: parsed.to_list,
            cc_list: parsed.cc_list,
            bcc_list: parsed.bcc_list,
            body_text: parsed.body_text,
            body_html_raw: parsed.body_html,
            has_attachments: parsed.has_attachments,
            is_read: false,
            is_starred: false,
            is_draft: false,
            date: parsed.date,
            remote_version: None,
            is_deleted: false,
            deleted_at: None,
            created_at: now,
            updated_at: now,
        });
    }
    Ok(new_messages)
}

/// Persists fetched messages to SQLite, marks them `search_pending` for main-app
/// Tantivy indexing, evaluates local mail rules, and summarizes the top
/// notification candidate.
pub fn store_and_summarize_messages(
    store: &Store,
    account_id: &str,
    inbox_folder_id: &str,
    messages: Vec<Message>,
) -> Result<WakeupSyncResult> {
    let rules = store.list_rules().unwrap_or_default();
    let rule_engine = RuleEngine::new(&rules);

    let mut inserted_ids = Vec::new();
    let mut notify_candidates: Vec<Message> = Vec::new();

    for mut msg in messages {
        if store.has_message_by_remote_id(account_id, &msg.remote_id)? {
            continue;
        }
        let actions = rule_engine.evaluate(&msg);
        let mut target_folder = inbox_folder_id.to_string();
        let mut suppressed = msg.is_read;

        for action in &actions {
            match action {
                RuleAction::MarkRead => {
                    msg.is_read = true;
                    suppressed = true;
                }
                RuleAction::Archive => {
                    suppressed = true;
                    if let Ok(Some(archive)) =
                        store.find_folder_by_role(account_id, FolderRole::Archive)
                    {
                        target_folder = archive.id;
                    }
                }
                RuleAction::MoveToFolder(folder_id) => {
                    target_folder = folder_id.clone();
                }
                RuleAction::AddLabel(_) | RuleAction::SetKanbanColumn(_) => {}
            }
        }

        store.insert_message(&msg, std::slice::from_ref(&target_folder))?;
        inserted_ids.push(msg.id.clone());

        let now = now_timestamp();
        for action in actions {
            match action {
                RuleAction::AddLabel(label) => {
                    let _ = store.add_label(&msg.id, &label);
                }
                RuleAction::SetKanbanColumn(col) => {
                    let _ = store.upsert_kanban_card(&KanbanCard {
                        message_id: msg.id.clone(),
                        column: col,
                        position: 0,
                        created_at: now,
                        updated_at: now,
                    });
                }
                RuleAction::MarkRead | RuleAction::Archive | RuleAction::MoveToFolder(_) => {}
            }
        }

        if !suppressed {
            notify_candidates.push(msg);
        }
    }

    if !inserted_ids.is_empty() {
        store.add_search_pending(&inserted_ids, "index")?;
    }

    let total_unread: u32 = store
        .get_unread_counts_by_account()?
        .into_iter()
        .map(|(_, c)| c)
        .sum();

    notify_candidates.sort_by_key(|m| std::cmp::Reverse(m.date));
    let newest = notify_candidates.first();

    Ok(WakeupSyncResult {
        ok: true,
        should_notify: newest.is_some(),
        account_id: account_id.to_string(),
        message_id: newest.map(|m| m.id.clone()),
        sender_name: newest.map(|m| {
            if !m.from_name.trim().is_empty() {
                m.from_name.clone()
            } else {
                m.from_address.clone()
            }
        }),
        sender_address: newest.map(|m| m.from_address.clone()),
        subject: newest.map(|m| m.subject.clone()),
        snippet: newest.map(|m| m.snippet.clone()),
        new_count: notify_candidates.len() as u32,
        total_unread,
        error: None,
    })
}

pub async fn sync_wakeup_mail(req: WakeupSyncRequest) -> WakeupSyncResult {
    let timeout = Duration::from_secs(req.timeout_secs.clamp(5, 25));
    let account_id = req.account_id.clone();
    match tokio::time::timeout(timeout, sync_wakeup_mail_inner(&req)).await {
        Ok(Ok(res)) => res,
        Ok(Err(err)) => WakeupSyncResult::error_result(&account_id, err),
        Err(_) => WakeupSyncResult::error_result(
            &account_id,
            format!(
                "Background push sync timed out after {}s",
                timeout.as_secs()
            ),
        ),
    }
}

async fn sync_wakeup_mail_inner(req: &WakeupSyncRequest) -> Result<WakeupSyncResult> {
    let db_path = req.data_dir.join("db").join("pebble.db");
    if !Path::new(&db_path).exists() {
        return Err(PebbleError::Storage(format!(
            "Pebble database not found at {}",
            db_path.display()
        )));
    }
    let store = Store::open(&db_path)?;
    let crypto = CryptoService::from_key_hex(&req.dek_hex)?;
    let account = store
        .get_account(&req.account_id)?
        .ok_or_else(|| PebbleError::Validation(format!("Account {} not found", req.account_id)))?;
    let inbox = ensure_inbox_folder(&store, &account)?;
    let auth_bytes = load_decrypted_auth_blob(&store, &crypto, &account.id)?;

    let fetched = match account.provider {
        ProviderType::Imap => fetch_recent_imap(&store, &account, &inbox, &auth_bytes).await?,
        ProviderType::Gmail => fetch_recent_gmail(&store, &account, &auth_bytes).await?,
        ProviderType::Outlook => {
            fetch_recent_outlook(&store, &account, &inbox, &auth_bytes).await?
        }
        ProviderType::Pop3 => fetch_recent_pop3(&store, &account, &auth_bytes).await?,
    };

    store_and_summarize_messages(&store, &account.id, &inbox.id, fetched)
}

unsafe fn read_c_str(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr)
        .to_str()
        .ok()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// C-ABI entry point invoked by iOS `UNNotificationServiceExtension` and Android JNI wrappers.
///
/// Uses a single-threaded Tokio `current_thread` runtime to keep peak RAM
/// well below iOS's 24 MB notification extension limit.
///
/// # Safety
/// All non-null pointer arguments must be valid NUL-terminated UTF-8 strings.
#[no_mangle]
pub unsafe extern "C" fn pebble_nse_handle_push(
    data_dir_utf8: *const c_char,
    dek_hex_utf8: *const c_char,
    account_id_utf8: *const c_char,
    cursor_hint_utf8: *const c_char,
) -> *mut c_char {
    let data_dir = read_c_str(data_dir_utf8);
    let dek_hex = read_c_str(dek_hex_utf8);
    let account_id = read_c_str(account_id_utf8);
    let cursor_hint = read_c_str(cursor_hint_utf8);

    let result = match (data_dir, dek_hex, account_id) {
        (Some(dir), Some(dek), Some(acc)) => {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build();
            match rt {
                Ok(rt) => rt.block_on(sync_wakeup_mail(WakeupSyncRequest {
                    data_dir: PathBuf::from(dir),
                    dek_hex: dek,
                    account_id: acc,
                    cursor_hint,
                    timeout_secs: DEFAULT_WAKEUP_TIMEOUT_SECS,
                })),
                Err(e) => WakeupSyncResult::error_result(&acc, format!("Tokio runtime error: {e}")),
            }
        }
        (_, _, acc) => WakeupSyncResult::error_result(
            acc.as_deref().unwrap_or(""),
            "Missing required data_dir, dek_hex, or account_id",
        ),
    };

    let json = serde_json::to_string(&result).unwrap_or_else(|_| {
        r#"{"ok":false,"should_notify":false,"error":"serialization failed"}"#.to_string()
    });
    CString::new(json)
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// Frees a JSON string previously returned by [`pebble_nse_handle_push`].
///
/// # Safety
/// `ptr` must either be null or a pointer previously returned by `pebble_nse_handle_push`.
#[no_mangle]
pub unsafe extern "C" fn pebble_nse_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

/// Android JNI entry point matching `com.vitta.pebble.PebblePushBridge.handlePush`.
#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_com_vitta_pebble_PebblePushBridge_handlePush<'local>(
    mut env: jni::JNIEnv<'local>,
    _class: jni::objects::JClass<'local>,
    data_dir: jni::objects::JString<'local>,
    dek_hex: jni::objects::JString<'local>,
    account_id: jni::objects::JString<'local>,
    cursor_hint: jni::objects::JString<'local>,
) -> jni::sys::jstring {
    let dir: String = env
        .get_string(&data_dir)
        .map(Into::into)
        .unwrap_or_default();
    let dek: String = env.get_string(&dek_hex).map(Into::into).unwrap_or_default();
    let acc: String = env
        .get_string(&account_id)
        .map(Into::into)
        .unwrap_or_default();
    let cursor: Option<String> = if cursor_hint.is_null() {
        None
    } else {
        env.get_string(&cursor_hint)
            .ok()
            .map(Into::into)
            .filter(|s: &String| !s.trim().is_empty())
    };

    let result = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt.block_on(sync_wakeup_mail(WakeupSyncRequest {
            data_dir: PathBuf::from(dir),
            dek_hex: dek,
            account_id: acc,
            cursor_hint: cursor,
            timeout_secs: DEFAULT_WAKEUP_TIMEOUT_SECS,
        })),
        Err(e) => WakeupSyncResult::error_result(&acc, format!("Tokio runtime error: {e}")),
    };

    let json = serde_json::to_string(&result).unwrap_or_else(|_| {
        r#"{"ok":false,"should_notify":false,"error":"serialization failed"}"#.to_string()
    });
    env.new_string(json)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use pebble_core::Rule;

    fn seed_account_and_inbox(store: &Store) -> (Account, Folder) {
        let now = now_timestamp();
        let account = Account {
            id: "acc-1".to_string(),
            email: "alice@example.com".to_string(),
            display_name: "Alice".to_string(),
            account_label: None,
            provider_display_name: None,
            color: None,
            provider: ProviderType::Imap,
            created_at: now,
            updated_at: now,
        };
        store.insert_account(&account).unwrap();
        let inbox = ensure_inbox_folder(store, &account).unwrap();
        (account, inbox)
    }

    fn sample_message(account_id: &str, remote_id: &str, from: &str, subject: &str) -> Message {
        let now = now_timestamp();
        Message {
            id: new_id(),
            account_id: account_id.to_string(),
            remote_id: remote_id.to_string(),
            message_id_header: None,
            in_reply_to: None,
            references_header: None,
            thread_id: None,
            subject: subject.to_string(),
            snippet: "Hello from push wakeup".to_string(),
            from_address: from.to_string(),
            from_name: "Bob".to_string(),
            to_list: vec![],
            cc_list: vec![],
            bcc_list: vec![],
            body_text: "Hello from push wakeup".to_string(),
            body_html_raw: String::new(),
            has_attachments: false,
            is_read: false,
            is_starred: false,
            is_draft: false,
            date: now,
            remote_version: None,
            is_deleted: false,
            deleted_at: None,
            created_at: now,
            updated_at: now,
        }
    }

    #[test]
    fn stores_message_marks_search_pending_and_returns_notification_summary() {
        let store = Store::open_in_memory().unwrap();
        let (account, inbox) = seed_account_and_inbox(&store);
        let msg = sample_message(&account.id, "42", "bob@example.com", "Urgent review");

        let res = store_and_summarize_messages(&store, &account.id, &inbox.id, vec![msg.clone()])
            .unwrap();

        assert!(res.ok);
        assert!(res.should_notify);
        assert_eq!(res.new_count, 1);
        assert_eq!(res.total_unread, 1);
        assert_eq!(res.message_id.as_deref(), Some(msg.id.as_str()));
        assert_eq!(res.sender_name.as_deref(), Some("Bob"));
        assert_eq!(res.subject.as_deref(), Some("Urgent review"));

        let pending = store.list_search_pending().unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0], (msg.id, "index".to_string()));
    }

    #[test]
    fn mark_read_rule_suppresses_push_notification_and_unread_count() {
        let store = Store::open_in_memory().unwrap();
        let (account, inbox) = seed_account_and_inbox(&store);
        let now = now_timestamp();
        store
            .insert_rule(&Rule {
                id: "rule-mute-news".to_string(),
                name: "Mute newsletters".to_string(),
                is_enabled: true,
                priority: 1,
                conditions: serde_json::json!({
                    "operator": "and",
                    "conditions": [{ "field": "from", "op": "contains", "value": "newsletter@" }]
                })
                .to_string(),
                actions: serde_json::json!([{ "type": "MarkRead" }]).to_string(),
                created_at: now,
                updated_at: now,
            })
            .unwrap();

        let msg = sample_message(&account.id, "99", "newsletter@shop.test", "Weekly deals");
        let res = store_and_summarize_messages(&store, &account.id, &inbox.id, vec![msg]).unwrap();

        assert!(res.ok);
        assert!(!res.should_notify);
        assert_eq!(res.new_count, 0);
        assert_eq!(res.total_unread, 0);
    }

    #[test]
    fn c_ffi_handles_missing_database_gracefully_and_frees_memory() {
        let dir = tempfile::tempdir().unwrap();
        let dir_c = CString::new(dir.path().to_str().unwrap()).unwrap();
        let dek_c = CString::new("01".repeat(32)).unwrap();
        let acc_c = CString::new("acc-missing").unwrap();

        let ptr = unsafe {
            pebble_nse_handle_push(
                dir_c.as_ptr(),
                dek_c.as_ptr(),
                acc_c.as_ptr(),
                std::ptr::null(),
            )
        };
        assert!(!ptr.is_null());
        let json_str = unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() };
        unsafe { pebble_nse_free_string(ptr) };

        let parsed: WakeupSyncResult = serde_json::from_str(&json_str).unwrap();
        assert!(!parsed.ok);
        assert!(!parsed.should_notify);
        assert!(parsed.error.unwrap().contains("database not found"));
    }
}
