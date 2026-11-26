use crate::badge;
use crate::commands::encrypted_store::{
    load_account_auth_data, load_secure_user_data, lock_secure_user_data_key,
    store_secure_user_data,
};
use crate::commands::indexing::recover_pending_search_operations;
use crate::commands::oauth::ensure_account_oauth_auth;
use crate::commands::sync_cmd;
use crate::state::AppState;
use pebble_core::{new_id, now_timestamp, PebbleError, ProviderType};
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager, State};
#[cfg(mobile)]
use tauri_plugin_notification::NotificationExt;
#[cfg(target_os = "ios")]
use tauri_plugin_notification::PermissionState;
use tracing::{info, warn};

const PUSH_CONFIG_KEY: &str = "mobile_push_config_v1";
const DEFAULT_PUSH_SERVER_URL: &str = "https://pebble-push.vitta.eu.org";
const DEFAULT_MOBILE_BUNDLE_ID: &str = "com.vitta.pebble";
const PUSH_CONFIG_UPDATED_EVENT: &str = "mobile:push-config-updated";

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredPushConfig {
    enabled: bool,
    server_url: String,
    device_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    device_secret: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    platform: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    push_token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    bundle_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    last_synced_at: Option<i64>,
}

impl Default for StoredPushConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            server_url: DEFAULT_PUSH_SERVER_URL.to_string(),
            device_id: new_id(),
            device_secret: None,
            platform: None,
            push_token: None,
            bundle_id: None,
            last_synced_at: None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PushConfigView {
    pub enabled: bool,
    pub server_url: String,
    pub device_id: String,
    pub platform: Option<String>,
    pub registered: bool,
    pub has_push_token: bool,
    pub last_synced_at: Option<i64>,
}

impl From<&StoredPushConfig> for PushConfigView {
    fn from(cfg: &StoredPushConfig) -> Self {
        Self {
            enabled: cfg.enabled,
            server_url: cfg.server_url.clone(),
            device_id: cfg.device_id.clone(),
            platform: cfg.platform.clone(),
            registered: cfg.device_secret.is_some(),
            has_push_token: cfg
                .push_token
                .as_deref()
                .is_some_and(|t| !t.trim().is_empty()),
            last_synced_at: cfg.last_synced_at,
        }
    }
}

#[derive(Debug, Serialize)]
struct RegisterDeviceBody<'a> {
    device_id: &'a str,
    platform: &'a str,
    push_token: &'a str,
    bundle_id: &'a str,
}

#[derive(Debug, Deserialize)]
struct RegisterDeviceResponse {
    device_secret: String,
}

#[derive(Debug, Serialize)]
struct UpsertWatchBody {
    provider: String,
    email: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    cursor: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    watch_secret: Option<serde_json::Value>,
}

fn validate_server_url(raw: &str) -> Result<String, PebbleError> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(PebbleError::Validation(
            "Push server URL cannot be empty".into(),
        ));
    }
    let lower = trimmed.to_ascii_lowercase();
    let is_https = lower.starts_with("https://");
    let is_local_http = lower.starts_with("http://127.0.0.1")
        || lower.starts_with("http://localhost")
        || lower.starts_with("http://10.0.2.2");
    if !is_https && !is_local_http {
        return Err(PebbleError::Validation(
            "Push server URL must use https:// (or localhost for local development)".into(),
        ));
    }
    Ok(trimmed.to_string())
}

fn validate_platform(platform: &str) -> Result<&'static str, PebbleError> {
    match platform.trim().to_ascii_lowercase().as_str() {
        "ios" => Ok("ios"),
        "android" => Ok("android"),
        other => Err(PebbleError::Validation(format!(
            "Unsupported push platform '{other}': only 'ios' (APNs) and 'android' (FCM) are supported"
        ))),
    }
}

fn load_config(state: &AppState) -> Result<StoredPushConfig, PebbleError> {
    match load_secure_user_data(&state.crypto, &state.store, PUSH_CONFIG_KEY)? {
        Some(bytes) => serde_json::from_slice(&bytes)
            .map_err(|e| PebbleError::Internal(format!("Invalid stored push config: {e}"))),
        None => Ok(StoredPushConfig::default()),
    }
}

fn save_config(state: &AppState, cfg: &StoredPushConfig) -> Result<(), PebbleError> {
    let bytes = serde_json::to_vec(cfg)
        .map_err(|e| PebbleError::Internal(format!("Failed to serialize push config: {e}")))?;
    store_secure_user_data(&state.crypto, &state.store, PUSH_CONFIG_KEY, &bytes)
}

fn build_http_client() -> Result<reqwest::Client, PebbleError> {
    reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(15))
        .user_agent("Pebble-Mobile/0.1")
        .build()
        .map_err(|e| PebbleError::Network(format!("Push HTTP client error: {e}")))
}

#[cfg(any(mobile, test))]
fn permission_state_to_str(state: tauri::plugin::PermissionState) -> &'static str {
    match state {
        tauri::plugin::PermissionState::Granted => "granted",
        tauri::plugin::PermissionState::Denied => "denied",
        tauri::plugin::PermissionState::Prompt
        | tauri::plugin::PermissionState::PromptWithRationale => "prompt",
    }
}

fn emit_push_config_updated(app: &AppHandle, view: &PushConfigView) {
    let _ = app.emit(PUSH_CONFIG_UPDATED_EVENT, view.clone());
}

async fn register_device_with_relay(
    state: &AppState,
    platform: &str,
    token: &str,
    bundle_id: &str,
) -> Result<PushConfigView, PebbleError> {
    let (server_url, device_id, existing_secret, enabled) = {
        let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
        let mut cfg = load_config(state)?;
        cfg.platform = Some(platform.to_string());
        cfg.push_token = Some(token.to_string());
        cfg.bundle_id = Some(bundle_id.to_string());
        save_config(state, &cfg)?;
        (
            cfg.server_url.clone(),
            cfg.device_id.clone(),
            cfg.device_secret.clone(),
            cfg.enabled,
        )
    };

    if !enabled {
        let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
        let cfg = load_config(state)?;
        return Ok(PushConfigView::from(&cfg));
    }

    let client = build_http_client()?;
    let mut req = client
        .post(format!("{server_url}/v1/devices/register"))
        .json(&RegisterDeviceBody {
            device_id: &device_id,
            platform,
            push_token: token,
            bundle_id,
        });
    if let Some(secret) = existing_secret {
        req = req.bearer_auth(format!("{device_id}:{secret}"));
    }

    let resp = req
        .send()
        .await
        .map_err(|e| PebbleError::Network(format!("Push device registration failed: {e}")))?;
    if !resp.status().is_success() {
        let status = resp.status();
        let body = resp.text().await.unwrap_or_default();
        return Err(PebbleError::Network(format!(
            "Push server rejected device registration ({status}): {body}"
        )));
    }
    let parsed: RegisterDeviceResponse = resp
        .json()
        .await
        .map_err(|e| PebbleError::Network(format!("Invalid push registration response: {e}")))?;

    {
        let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
        let mut cfg = load_config(state)?;
        cfg.device_secret = Some(parsed.device_secret);
        cfg.last_synced_at = Some(now_timestamp());
        save_config(state, &cfg)?;
    }

    if let Err(err) = sync_push_watches_inner(state).await {
        warn!("Registered push device, but initial watch sync failed: {err}");
    }

    let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
    let cfg = load_config(state)?;
    Ok(PushConfigView::from(&cfg))
}

/// Persists a device token received directly from native iOS/Android callbacks
/// and registers it with the push relay if push notifications are enabled.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub async fn handle_native_push_token(
    app: AppHandle,
    platform: &str,
    push_token: String,
    bundle_id: Option<String>,
) {
    let Ok(platform) = validate_platform(platform) else {
        return;
    };
    let token = push_token.trim().to_string();
    if token.is_empty() {
        return;
    }
    let bundle_id = bundle_id
        .map(|b| b.trim().to_string())
        .filter(|b| !b.is_empty())
        .unwrap_or_else(|| DEFAULT_MOBILE_BUNDLE_ID.to_string());

    let Some(state) = app.try_state::<AppState>() else {
        warn!("AppState not ready while handling native push token");
        return;
    };

    match register_device_with_relay(&state, platform, &token, &bundle_id).await {
        Ok(view) => {
            emit_push_config_updated(&app, &view);
        }
        Err(err) => {
            warn!("Native {platform} push token registration failed: {err}");
            if let Ok(cfg) = {
                let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
                load_config(&state)
            } {
                emit_push_config_updated(&app, &PushConfigView::from(&cfg));
            }
        }
    }
}

/// Checks OS notification permission state on mobile without prompting the user.
#[tauri::command]
pub async fn get_mobile_push_permission(
    app: AppHandle,
) -> std::result::Result<String, PebbleError> {
    #[cfg(mobile)]
    {
        let app_for_check = app.clone();
        let state =
            tokio::task::spawn_blocking(move || app_for_check.notification().permission_state())
                .await
                .map_err(|e| {
                    PebbleError::Internal(format!("Notification permission task failed: {e}"))
                })?
                .map_err(|e| {
                    PebbleError::Internal(format!("Failed to check notification permission: {e}"))
                })?;

        let status = permission_state_to_str(state);
        #[cfg(target_os = "ios")]
        if matches!(state, PermissionState::Granted) {
            crate::ios_push::register_ios_remote_notifications(&app);
        }
        Ok(status.to_string())
    }
    #[cfg(not(mobile))]
    {
        let _ = app;
        Ok("granted".to_string())
    }
}

/// Prompts the OS notification permission dialog on mobile (iOS `UNUserNotificationCenter`,
/// Android 13+ `POST_NOTIFICATIONS`) and triggers iOS APNs registration when granted.
#[tauri::command]
pub async fn request_mobile_push_permission(
    app: AppHandle,
) -> std::result::Result<String, PebbleError> {
    #[cfg(mobile)]
    {
        let app_for_req = app.clone();
        let state =
            tokio::task::spawn_blocking(move || app_for_req.notification().request_permission())
                .await
                .map_err(|e| {
                    PebbleError::Internal(format!("Notification permission task failed: {e}"))
                })?
                .map_err(|e| {
                    PebbleError::Internal(format!("Failed to request notification permission: {e}"))
                })?;

        let status = permission_state_to_str(state);
        info!("Mobile notification permission result: {status}");

        #[cfg(target_os = "ios")]
        if matches!(state, PermissionState::Granted) {
            crate::ios_push::register_ios_remote_notifications(&app);
        }
        Ok(status.to_string())
    }
    #[cfg(not(mobile))]
    {
        let _ = app;
        Ok("granted".to_string())
    }
}

#[tauri::command]
pub async fn get_push_config(
    state: State<'_, AppState>,
) -> std::result::Result<PushConfigView, PebbleError> {
    let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
    let cfg = load_config(&state)?;
    Ok(PushConfigView::from(&cfg))
}

#[tauri::command]
pub async fn save_push_settings(
    app: AppHandle,
    state: State<'_, AppState>,
    enabled: bool,
    server_url: String,
) -> std::result::Result<PushConfigView, PebbleError> {
    let validated_url = validate_server_url(&server_url)?;
    let cached_registration = {
        let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
        let mut cfg = load_config(&state)?;
        let url_changed = cfg.server_url != validated_url;
        cfg.enabled = enabled;
        cfg.server_url = validated_url;
        if url_changed {
            cfg.device_secret = None;
            cfg.last_synced_at = None;
        }
        save_config(&state, &cfg)?;

        if cfg.enabled && (cfg.device_secret.is_none() || url_changed) {
            match (cfg.platform.clone(), cfg.push_token.clone()) {
                (Some(platform), Some(token)) if !token.trim().is_empty() => Some((
                    platform,
                    token,
                    cfg.bundle_id
                        .clone()
                        .unwrap_or_else(|| DEFAULT_MOBILE_BUNDLE_ID.to_string()),
                )),
                _ => None,
            }
        } else {
            None
        }
    };

    if let Some((platform, token, bundle_id)) = cached_registration {
        if let Ok(valid_platform) = validate_platform(&platform) {
            match register_device_with_relay(&state, valid_platform, &token, &bundle_id).await {
                Ok(view) => {
                    emit_push_config_updated(&app, &view);
                    return Ok(view);
                }
                Err(err) => {
                    warn!("Saved push settings, but automatic device registration failed: {err}");
                }
            }
        }
    }

    let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
    let cfg = load_config(&state)?;
    let view = PushConfigView::from(&cfg);
    emit_push_config_updated(&app, &view);
    Ok(view)
}

#[tauri::command]
pub async fn register_push_device(
    app: AppHandle,
    state: State<'_, AppState>,
    platform: String,
    push_token: String,
    bundle_id: Option<String>,
) -> std::result::Result<PushConfigView, PebbleError> {
    let platform = validate_platform(&platform)?;
    let token = push_token.trim().to_string();
    if token.is_empty() {
        return Err(PebbleError::Validation("Push token cannot be empty".into()));
    }
    let bundle_id = bundle_id
        .map(|b| b.trim().to_string())
        .filter(|b| !b.is_empty())
        .unwrap_or_else(|| DEFAULT_MOBILE_BUNDLE_ID.to_string());

    let view = register_device_with_relay(&state, platform, &token, &bundle_id).await?;
    emit_push_config_updated(&app, &view);
    Ok(view)
}

#[tauri::command]
pub async fn sync_push_watches(
    state: State<'_, AppState>,
) -> std::result::Result<u32, PebbleError> {
    sync_push_watches_inner(&state).await
}

async fn sync_push_watches_inner(state: &AppState) -> Result<u32, PebbleError> {
    let cfg = {
        let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
        load_config(state)?
    };
    if !cfg.enabled {
        return Ok(0);
    }
    let Some(secret) = cfg.device_secret.as_deref() else {
        return Err(PebbleError::Validation(
            "Device is not yet registered with the push server".into(),
        ));
    };

    let bearer = format!("{}:{}", cfg.device_id, secret);
    let client = build_http_client()?;
    let accounts = state.store.list_accounts()?;
    let mut synced = 0_u32;

    for account in accounts {
        let body = match account.provider {
            ProviderType::Gmail => {
                let cursor = state
                    .store
                    .get_sync_state(&account.id)
                    .ok()
                    .flatten()
                    .and_then(|s| s.last_sync_cursor);
                // Gmail Pub/Sub watch only needs the mailbox email and history cursor;
                // no Gmail OAuth token needs to be persisted on the push server.
                UpsertWatchBody {
                    provider: "gmail".to_string(),
                    email: account.email.clone(),
                    cursor,
                    watch_secret: None,
                }
            }
            ProviderType::Outlook => {
                let auth = ensure_account_oauth_auth(state, &account.id, "outlook")
                    .await
                    .ok();
                let watch_secret = auth.map(|a| {
                    serde_json::json!({
                        "access_token": a.tokens.access_token,
                        "refresh_token": a.tokens.refresh_token,
                        "expires_at": a.tokens.expires_at,
                    })
                });
                let cursor = state
                    .store
                    .get_sync_state(&account.id)
                    .ok()
                    .flatten()
                    .and_then(|s| s.last_sync_cursor);
                UpsertWatchBody {
                    provider: "outlook".to_string(),
                    email: account.email.clone(),
                    cursor,
                    watch_secret,
                }
            }
            ProviderType::Imap => {
                let raw_auth = load_account_auth_data(&state.crypto, &state.store, &account.id)?;
                let watch_secret = raw_auth.and_then(|bytes| {
                    let parsed: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
                    parsed.get("imap").cloned()
                });
                UpsertWatchBody {
                    provider: "imap".to_string(),
                    email: account.email.clone(),
                    cursor: None,
                    watch_secret,
                }
            }
            ProviderType::Pop3 => {
                let raw_auth = load_account_auth_data(&state.crypto, &state.store, &account.id)?;
                let watch_secret = raw_auth
                    .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok());
                UpsertWatchBody {
                    provider: "pop3".to_string(),
                    email: account.email.clone(),
                    cursor: None,
                    watch_secret,
                }
            }
        };

        let resp = client
            .put(format!("{}/v1/watches/{}", cfg.server_url, account.id))
            .bearer_auth(&bearer)
            .json(&body)
            .send()
            .await
            .map_err(|e| {
                PebbleError::Network(format!(
                    "Failed to sync push watch for {}: {e}",
                    account.email
                ))
            })?;

        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            warn!(
                "Push server rejected watch for {} ({status}): {text}",
                account.email
            );
            continue;
        }
        synced += 1;
    }

    {
        let _guard = lock_secure_user_data_key(state, PUSH_CONFIG_KEY).await;
        let mut updated = load_config(state)?;
        updated.last_synced_at = Some(now_timestamp());
        save_config(state, &updated)?;
    }

    Ok(synced)
}

/// Completely removes this device and all encrypted watch secrets from the push
/// server and wipes local push registration (App Store Review Guideline 5.1.1(v)).
#[tauri::command]
pub async fn unregister_push_device(
    app: AppHandle,
    state: State<'_, AppState>,
) -> std::result::Result<PushConfigView, PebbleError> {
    let existing = {
        let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
        load_config(&state)?
    };

    if let Some(secret) = existing.device_secret.as_deref() {
        if let Ok(client) = build_http_client() {
            let bearer = format!("{}:{}", existing.device_id, secret);
            match client
                .delete(format!("{}/v1/devices/me", existing.server_url))
                .bearer_auth(&bearer)
                .send()
                .await
            {
                Ok(resp) if resp.status().is_success() || resp.status().as_u16() == 404 => {
                    info!(
                        "Unregistered device {} from push server",
                        existing.device_id
                    );
                }
                Ok(resp) => {
                    warn!(
                        "Push server returned {} while deleting device {}",
                        resp.status(),
                        existing.device_id
                    );
                }
                Err(err) => {
                    warn!("Failed to reach push server while deleting device: {err}");
                }
            }
        }
    }

    let _guard = lock_secure_user_data_key(&state, PUSH_CONFIG_KEY).await;
    let reset = StoredPushConfig {
        enabled: false,
        server_url: existing.server_url,
        device_id: new_id(),
        device_secret: None,
        platform: existing.platform,
        push_token: None,
        bundle_id: existing.bundle_id,
        last_synced_at: None,
    };
    save_config(&state, &reset)?;
    let view = PushConfigView::from(&reset);
    emit_push_config_updated(&app, &view);
    Ok(view)
}

/// Coordinates mobile foreground/background transitions with sync loops and
/// background-extension Tantivy index recovery.
#[tauri::command]
pub async fn mobile_app_lifecycle(
    app: AppHandle,
    state: State<'_, AppState>,
    lifecycle_state: String,
) -> std::result::Result<(), PebbleError> {
    match lifecycle_state.trim().to_ascii_lowercase().as_str() {
        "background" => {
            let handles = {
                let mut map = state.sync_handles.lock().await;
                std::mem::take(&mut *map)
            };
            for (account_id, handle) in handles {
                let _ = handle.stop_tx.send(true);
                handle.task.abort();
                info!("Paused sync worker for {account_id} on mobile background");
            }
            Ok(())
        }
        "foreground" => {
            // Re-index any messages written to SQLite by `pebble-nse` while
            // the main app process was suspended or terminated.
            let store = state.store.clone();
            let search = state.search.clone();
            let _ = tokio::task::spawn_blocking(move || {
                match recover_pending_search_operations(&store, &search) {
                    Ok(count) if count > 0 => {
                        info!("Indexed {count} message(s) synced in background notification extension");
                    }
                    Ok(_) => {}
                    Err(err) => warn!("Foreground search recovery failed: {err}"),
                }
            })
            .await;

            let app_clone = app.clone();
            tauri::async_runtime::spawn(async move {
                sync_cmd::resume_all_syncs(app_clone.clone()).await;
                badge::request_refresh(&app_clone);
            });
            Ok(())
        }
        other => Err(PebbleError::Validation(format!(
            "Unknown mobile lifecycle state '{other}': expected 'foreground' or 'background'"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_server_url_requires_https_except_localhost() {
        assert_eq!(
            validate_server_url("https://push.example.com/").unwrap(),
            "https://push.example.com"
        );
        assert_eq!(
            validate_server_url("http://127.0.0.1:8787/").unwrap(),
            "http://127.0.0.1:8787"
        );
        assert!(validate_server_url("http://push.example.com").is_err());
        assert!(validate_server_url("   ").is_err());
    }

    #[test]
    fn validate_platform_accepts_ios_and_android_only() {
        assert_eq!(validate_platform("iOS").unwrap(), "ios");
        assert_eq!(validate_platform("android").unwrap(), "android");
        assert!(validate_platform("huawei").is_err());
        assert!(validate_platform("desktop").is_err());
    }

    #[test]
    fn permission_state_maps_to_expected_labels() {
        use tauri::plugin::PermissionState;
        assert_eq!(permission_state_to_str(PermissionState::Granted), "granted");
        assert_eq!(permission_state_to_str(PermissionState::Denied), "denied");
        assert_eq!(permission_state_to_str(PermissionState::Prompt), "prompt");
        assert_eq!(
            permission_state_to_str(PermissionState::PromptWithRationale),
            "prompt"
        );
    }
}
