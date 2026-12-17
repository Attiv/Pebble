use crate::db::{PushDb, WatchTarget};
use crate::dispatch::{PushDispatcher, WakeupSignal};
#[path = "imap_arrivals.rs"]
mod arrivals;
use pebble_mail::idle::IdleEvent;
use pebble_mail::{
    ConnectionSecurity, ImapConfig, ImapProvider, Pop3Config, Pop3Provider, ProxyConfig,
};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{watch, Mutex};
use tokio::task::JoinHandle;
use tracing::{debug, info, warn};

const MIN_BACKOFF_SECS: u64 = 30;
const MAX_BACKOFF_SECS: u64 = 1800;
const POP3_POLL_SECS: u64 = 180;

#[derive(Debug, Deserialize)]
struct WatchImapSecret {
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

impl WatchImapSecret {
    fn into_config(self) -> ImapConfig {
        let security = self.security.unwrap_or(match self.use_tls {
            Some(false) => ConnectionSecurity::Plain,
            _ => ConnectionSecurity::Tls,
        });
        ImapConfig {
            host: self.host,
            port: self.port,
            username: self.username,
            password: self.password,
            security,
            accept_invalid_certs: self.accept_invalid_certs,
            proxy: self.proxy,
        }
    }
}

struct RunningWatcher {
    stop_tx: watch::Sender<bool>,
    handle: JoinHandle<()>,
}

/// Manages one lightweight Tokio task per active IMAP/POP3 watch.
///
/// Gmail and Outlook use incoming webhooks instead of persistent connections.
pub struct WatcherSupervisor {
    db: Arc<PushDb>,
    dispatcher: Arc<PushDispatcher>,
    tasks: Mutex<HashMap<(String, String), RunningWatcher>>,
}

impl WatcherSupervisor {
    pub fn new(db: Arc<PushDb>, dispatcher: Arc<PushDispatcher>) -> Self {
        Self {
            db,
            dispatcher,
            tasks: Mutex::new(HashMap::new()),
        }
    }

    pub async fn sync_all_from_db(&self) {
        let targets = match self.db.list_polling_targets() {
            Ok(t) => t,
            Err(e) => {
                warn!("Failed to load polling watch targets from DB: {e}");
                return;
            }
        };
        let mut active_keys = std::collections::HashSet::new();
        for target in targets {
            let key = (
                target.device.device_id.clone(),
                target.watch.account_id.clone(),
            );
            active_keys.insert(key.clone());
            self.ensure_running(target).await;
        }
        let mut tasks = self.tasks.lock().await;
        let stale: Vec<(String, String)> = tasks
            .keys()
            .filter(|k| !active_keys.contains(*k))
            .cloned()
            .collect();
        for key in stale {
            if let Some(watcher) = tasks.remove(&key) {
                let _ = watcher.stop_tx.send(true);
                watcher.handle.abort();
            }
        }
    }

    pub async fn stop_device(&self, device_id: &str) {
        let mut tasks = self.tasks.lock().await;
        let keys: Vec<(String, String)> = tasks
            .keys()
            .filter(|(d, _)| d == device_id)
            .cloned()
            .collect();
        for key in keys {
            if let Some(watcher) = tasks.remove(&key) {
                let _ = watcher.stop_tx.send(true);
                watcher.handle.abort();
            }
        }
    }

    pub async fn stop_watch(&self, device_id: &str, account_id: &str) {
        let mut tasks = self.tasks.lock().await;
        if let Some(watcher) = tasks.remove(&(device_id.to_string(), account_id.to_string())) {
            let _ = watcher.stop_tx.send(true);
            watcher.handle.abort();
        }
    }

    pub async fn restart_watch(&self, device_id: &str, account_id: &str) {
        self.stop_watch(device_id, account_id).await;
        self.sync_all_from_db().await;
    }

    async fn ensure_running(&self, target: WatchTarget) {
        let key = (
            target.device.device_id.clone(),
            target.watch.account_id.clone(),
        );
        let mut tasks = self.tasks.lock().await;
        if let Some(existing) = tasks.get(&key) {
            if !existing.handle.is_finished() {
                return;
            }
            tasks.remove(&key);
        }

        let (stop_tx, stop_rx) = watch::channel(false);
        let db = Arc::clone(&self.db);
        let dispatcher = Arc::clone(&self.dispatcher);
        let handle = tokio::spawn(async move {
            match target.watch.provider.as_str() {
                "imap" => run_imap_watcher(db, dispatcher, target, stop_rx).await,
                "pop3" => run_pop3_watcher(db, dispatcher, target, stop_rx).await,
                _ => {}
            }
        });
        tasks.insert(key, RunningWatcher { stop_tx, handle });
    }
}

async fn run_imap_watcher(
    db: Arc<PushDb>,
    dispatcher: Arc<PushDispatcher>,
    target: WatchTarget,
    mut stop_rx: watch::Receiver<bool>,
) {
    let Some(cipher) = target.watch.encrypted_secret.as_deref() else {
        return;
    };
    let secret_bytes =
        match db.decrypt_watch_secret(&target.device.device_id, &target.watch.account_id, cipher) {
            Ok(b) => b,
            Err(e) => {
                warn!(
                    "Cannot decrypt IMAP watch secret for {}: {e}",
                    target.watch.account_id
                );
                return;
            }
        };
    let imap_secret: WatchImapSecret = match serde_json::from_slice(&secret_bytes) {
        Ok(s) => s,
        Err(e) => {
            warn!(
                "Malformed IMAP watch secret for {}: {e}",
                target.watch.account_id
            );
            return;
        }
    };

    let provider = ImapProvider::new(imap_secret.into_config());
    let mut backoff_secs = MIN_BACKOFF_SECS;
    let mut state=arrivals::Arrival::decode(target.watch.cursor_state.as_deref());
    let mut first=true;
    info!("Started IMAP push watcher");
    loop {
        if *stop_rx.borrow() {
            break;
        }
        if let Err(err) = provider.connect().await {
            warn!(
                "IMAP watcher connect failed for {} (retry in {}s): {err}",
                target.watch.account_id, backoff_secs
            );
            if sleep_or_stop(&mut stop_rx, Duration::from_secs(backoff_secs)).await {
                break;
            }
            backoff_secs = (backoff_secs * 2).min(MAX_BACKOFF_SECS);
            continue;
        }

        backoff_secs = MIN_BACKOFF_SECS;
        let use_idle = provider.supports_idle().await;
        loop {
            if *stop_rx.borrow() { let _ = provider.disconnect().await; return; }
            // Observe only UID metadata (no mail headers or bodies). Bound the rate
            // even when an IDLE server continually emits unsolicited flag notices.
            let snapshot = async {
                let a = provider.get_mailbox_status("INBOX").await?;
                let highest = provider.fetch_all_uids("INBOX").await?.into_iter().max().unwrap_or(0);
                let b = provider.get_mailbox_status("INBOX").await?;
                Ok::<_, pebble_core::PebbleError>(a.uid_validity.filter(|v| *v != 0 && Some(*v) == b.uid_validity).map(|v|(v,highest)))
            };
            let observed = tokio::select! {
                _ = stop_rx.changed() => {let _=provider.disconnect().await;return;}
                res=snapshot=>res
            };
            match observed {
                Ok(Some((validity,highest)))=>{
                    let next=arrivals::Arrival::observe(state,validity,highest,first);
                    let persist=|s:arrivals::Arrival| db.update_watch_cursor(&target.device.device_id,&target.watch.account_id,&s.encode());
                    if state!=Some(next) && persist(next).is_err() {
                        warn!("IMAP cursor checkpoint unavailable; retaining observation for retry");
                    } else {
                        first=false;
                        state=Some(next);
                        if let Some(uid)=next.pending() {
                            let signal=WakeupSignal{
                            gmail_preview_id: None,account_id:target.watch.account_id.clone(),provider:"imap".to_string(),cursor:Some(uid.to_string())};
                            match dispatcher.dispatch(&db,&target.device,&signal).await {
                                crate::dispatch::DispatchOutcome::Sent=>{
                                    let done=next.delivered();
                                    state=Some(done);
                                    // Never resend an accepted notification because the
                                    // local checkpoint failed. Retry the write before
                                    // allowing any further network work.
                                    while persist(done).is_err() {
                                        warn!("IMAP accepted-cursor checkpoint pending");
                                        if sleep_or_stop(&mut stop_rx,Duration::from_secs(30)).await {let _=provider.disconnect().await;return;}
                                    }
                                }
                                crate::dispatch::DispatchOutcome::Unregistered=>{let _=provider.disconnect().await;return;}
                                _=>{ if sleep_or_stop(&mut stop_rx,Duration::from_secs(120)).await {let _=provider.disconnect().await;return;}continue; }
                            }
                        }
                    }
                }
                Ok(None)=>{warn!("IMAP UID validity missing or changed during observation; no push");}
                Err(_)=>{let _=provider.disconnect().await; if sleep_or_stop(&mut stop_rx,Duration::from_secs(30)).await{return;} break;}
            }
            // Even repeated IDLE signals cannot cause an unbounded requery loop.
            if sleep_or_stop(&mut stop_rx,Duration::from_secs(if use_idle {15} else {120})).await {let _=provider.disconnect().await;return;}
            if use_idle {
                let event=tokio::select!{
                    _=stop_rx.changed()=>{let _=provider.disconnect().await;return;}
                    r=provider.idle_wait("INBOX",Duration::from_secs(60))=>r
                };
                if !matches!(event,Ok(IdleEvent::NewMail|IdleEvent::Timeout)){
                    let _=provider.disconnect().await;if sleep_or_stop(&mut stop_rx,Duration::from_secs(30)).await{return;}break;
                }
            }
        }
    }
}

async fn run_pop3_watcher(
    db: Arc<PushDb>,
    dispatcher: Arc<PushDispatcher>,
    target: WatchTarget,
    mut stop_rx: watch::Receiver<bool>,
) {
    let Some(cipher) = target.watch.encrypted_secret.as_deref() else {
        return;
    };
    let secret_bytes =
        match db.decrypt_watch_secret(&target.device.device_id, &target.watch.account_id, cipher) {
            Ok(b) => b,
            Err(e) => {
                warn!(
                    "Cannot decrypt POP3 watch secret for {}: {e}",
                    target.watch.account_id
                );
                return;
            }
        };
    let cfg: Pop3Config = match serde_json::from_slice(&secret_bytes) {
        Ok(c) => c,
        Err(e) => {
            warn!(
                "Malformed POP3 watch secret for {}: {e}",
                target.watch.account_id
            );
            return;
        }
    };
    let provider = Pop3Provider::new(cfg);
    let mut last_uid = target.watch.cursor_state.clone();
    let mut backoff_secs = POP3_POLL_SECS;

    loop {
        if *stop_rx.borrow() {
            break;
        }
        match provider.list_messages().await {
            Ok(refs) => {
                backoff_secs = POP3_POLL_SECS;
                let newest_uid = refs.last().map(|r| r.uid.clone());
                if let Some(ref uid) = newest_uid {
                    let changed = last_uid.as_ref().is_some_and(|prev| prev != uid);
                    last_uid = Some(uid.clone());
                    let _ = db.update_watch_cursor(
                        &target.device.device_id,
                        &target.watch.account_id,
                        uid,
                    );
                    if changed {
                        let signal = WakeupSignal {
                            gmail_preview_id: None,
                            account_id: target.watch.account_id.clone(),
                            provider: "pop3".to_string(),
                            cursor: Some(uid.clone()),
                        };
                        let outcome = dispatcher.dispatch(&db, &target.device, &signal).await;
                        if outcome == crate::dispatch::DispatchOutcome::Unregistered {
                            return;
                        }
                    }
                }
            }
            Err(err) => {
                warn!("POP3 poll failed for {}: {err}", target.watch.account_id);
                backoff_secs = (backoff_secs * 2).min(MAX_BACKOFF_SECS);
            }
        }
        if sleep_or_stop(&mut stop_rx, Duration::from_secs(backoff_secs)).await {
            break;
        }
    }
}

async fn sleep_or_stop(stop_rx: &mut watch::Receiver<bool>, dur: Duration) -> bool {
    tokio::select! {
        _ = tokio::time::sleep(dur) => false,
        _ = stop_rx.changed() => true,
    }
}
