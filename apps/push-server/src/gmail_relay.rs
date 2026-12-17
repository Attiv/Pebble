use crate::{
    db::{Grant, PushDb},
    dispatch::{DispatchOutcome, PushDispatcher, WakeupSignal},
    gmail_google::{history_id, required, Config, ErrKind, Google, ProfileFailure, R},
};
use base64::{
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD as B64},
    Engine,
};
use rand::{rngs::OsRng, RngCore};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::sync::{Mutex, Notify};
fn now() -> i64 {
    pebble_core::now_timestamp()
}
fn random() -> String {
    let mut v = [0u8; 32];
    OsRng.fill_bytes(&mut v);
    B64.encode(v)
}
fn digest(v: &str) -> String {
    B64.encode(Sha256::digest(v.as_bytes()))
}
fn pin() -> String {
    use rand::Rng;
    format!("{:08}", OsRng.gen_range(0..100_000_000u32))
}
fn mailbox_identity(email: &str) -> Option<String> {
    let (local, host) = email.split_once('@')?;
    if email.len() > 254
        || local.is_empty()
        || host.is_empty()
        || host.contains('@')
        || email.chars().any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    Some(email.to_lowercase())
}
#[derive(Clone,Copy,Debug,PartialEq)]
pub enum BrowserError {
    InvalidState, Denied, TokenExchange, RequiredAccess, MissingOfflineGrant, Profile(ProfileFailure), WrongMailbox,
}
impl BrowserError {
    pub fn stage(self) -> &'static str {
        match self {
            Self::InvalidState => "invalid_or_expired_state", Self::Denied=>"google_denied",
            Self::TokenExchange=>"google_token_exchange", Self::RequiredAccess=>"required_access",
            Self::MissingOfflineGrant=>"offline_grant_missing", Self::Profile(_)=>"google_profile",
            Self::WrongMailbox=>"wrong_mailbox",
        }
    }
}
struct Pending {
    push_token: Option<String>,
    invite: Option<crate::gmail_beta::VerifiedInvite>,
    d: String,
    a: String,
    email: String,
    state: String,
    verifier: String,
    expires: i64,
    fail: u8,
    answer: Option<(String, String, String)>,
}
struct Access {
    value: String,
    expires: i64,
}
pub struct GmailRelay {
    pub google: Google,
    pub(crate) beta: Option<crate::gmail_beta::Gate>,
    db: Arc<PushDb>,
    dispatcher: Arc<PushDispatcher>,
    links: Mutex<HashMap<String, Pending>>,
    access: Mutex<HashMap<String, Access>>,
    upstream: Mutex<()>,
    wake: Notify,
}
impl GmailRelay {
    pub fn configured(
        db: Arc<PushDb>,
        dispatcher: Arc<PushDispatcher>,
    ) -> Result<Option<Arc<Self>>, String> {
        let Some(cfg) = Config::load()? else {
            return Ok(None);
        };
        db.gmail_setup()?;
        let beta = if std::env::var("GMAIL_BETA_ISOLATED").as_deref() == Ok("1") {
            let file = std::env::var("GMAIL_BETA_ENROLLMENT_FILE").map_err(|_| "beta enrollment file required")?;
            let gate = crate::gmail_beta::Gate::load(std::path::Path::new(&file), &cfg.invite_bindings)?;
            db.gmail_beta_setup()?;
            Some(gate)
        } else { None };
        Ok(Some(Arc::new(Self {
            beta,
            google: Google::new(cfg).map_err(|_| "Gmail TLS setup failed")?,
            db,
            dispatcher,
            links: Mutex::default(),
            access: Mutex::default(),
            upstream: Mutex::new(()),
            wake: Notify::new(),
        })))
    }
    pub async fn start(&self, d: &str, a: &str, chosen_email: Option<&str>) -> R<(String, String)> {
        self.start_inner(d, a, chosen_email, None, None).await
    }
    async fn start_inner(&self, d: &str, a: &str, chosen_email: Option<&str>, push_token: Option<String>, invite: Option<crate::gmail_beta::VerifiedInvite>) -> R<(String, String)> {
        let incoming = match chosen_email {
            Some(s) => Some(mailbox_identity(s).ok_or(ErrKind::Invalid)?),
            None => None,
        };
        let existing = self.db.gmail_email(d, a);
        let email = match (existing, incoming) {
            (Some(e), Some(chosen)) if chosen == e => e,
            (Some(e), None) => e,
            (None, Some(chosen)) => chosen,
            _ => return Err(ErrKind::Invalid),
        };
        if !self.google.cfg.permits_mailbox(d, a, &email) {
            return Err(ErrKind::Invalid);
        }
        let mut links = self.links.lock().await;
        links.retain(|_, p| p.expires > now() && !(p.d == d && p.a == a));
        if links.len() >= 128 {
            return Err(ErrKind::Temporary);
        }
        let link = random();
        let state = random();
        let verifier = random();
        let url = self.google.login(&state, &digest(&verifier));
        links.insert(
            digest(&link),
            Pending {
                push_token,
                invite,
                d: d.into(),
                a: a.into(),
                email,
                state: digest(&state),
                verifier,
                expires: now() + 600,
                fail: 0,
                answer: None,
            },
        );
        Ok((link, url))
    }
    async fn take_browser_state(&self, state: &str) -> Result<(String,String,String),BrowserError> {
        if state.len() != 43 {
            return Err(BrowserError::InvalidState);
        }
        let hashed = digest(state);
        let (identity, verifier, email) = {
            let mut links = self.links.lock().await;
            let (k, p) = links
                .iter_mut()
                .find(|(_, p)| p.state == hashed && p.expires > now())
                .ok_or(BrowserError::InvalidState)?;
            // Consume the state before exchange to reject double callbacks.
            p.state.clear();
            (k.clone(), std::mem::take(&mut p.verifier), p.email.clone())
        };
        Ok((identity, verifier, email))
    }
    pub async fn declined(&self,state:&str) -> BrowserError {
        match self.take_browser_state(state).await {
            Ok(_)=>BrowserError::Denied,
            Err(e)=>e,
        }
    }
    pub async fn callback(&self, state: &str, code: &str) -> Result<String,BrowserError> {
        if code.is_empty() || code.len()>4096 {
            return Err(BrowserError::InvalidState);
        }
        let (identity, verifier, email)=self.take_browser_state(state).await?;
        let oauth = self.google.token(Some((code, &verifier)), None).await
            .map_err(|e| if e==ErrKind::RequiredScope { BrowserError::RequiredAccess } else { BrowserError::TokenExchange })?;
        let access = required(&oauth, "access_token").map_err(|_|BrowserError::TokenExchange)?;
        let rt = required(&oauth, "refresh_token").map_err(|_|BrowserError::MissingOfflineGrant)?;
        if self.google.email(&access).await.map_err(BrowserError::Profile)? != email {
            return Err(BrowserError::WrongMailbox);
        }
        let value = pin();
        let mut links = self.links.lock().await;
        let p = links
            .get_mut(&identity)
            .filter(|p| p.expires > now())
            .ok_or(BrowserError::InvalidState)?;
        p.answer = Some((digest(&value), access, rt));
        Ok(value)
    }
    pub async fn finish(&self, d: &str, a: &str, flow: &str, answer: &str) -> R<()> {
        if flow.len() != 43 || answer.len() != 8 || !answer.bytes().all(|b| b.is_ascii_digit()) {
            return Err(ErrKind::Invalid);
        }
        let _guard = self.upstream.lock().await;
        let key = digest(flow);
        let mut links = self.links.lock().await;
        let p = links
            .get_mut(&key)
            .filter(|p| {
                p.d == d
                    && p.a == a
                    && p.expires > now()
                    && p.fail < 5
                    && self.google.cfg.permits_mailbox(d, a, &p.email)
            })
            .ok_or(ErrKind::Invalid)?;
        let ok = p.answer.as_ref().is_some_and(|x| x.0 == digest(answer));
        if !ok {
            p.fail += 1;
            return Err(ErrKind::Invalid);
        }
        let email=p.email.clone();
        let (_,access,rt)=p.answer.as_ref().ok_or(ErrKind::Invalid)?.clone();
        let invite=p.invite.clone();
        if invite.as_ref().is_some_and(|i|i.expires<=now()) {return Err(ErrKind::Reauthorize);}
        drop(links);
        let listener = self.db.gmail_email(d, a);
        if listener.as_ref().is_some_and(|mail| mail != &email) {
            return Err(ErrKind::Invalid);
        }
        let (base, exp) = match self.google.watch(&access, now()).await {
            Ok(v)=>v,
            Err(e)=> {
                if self.beta.is_some() { tracing::warn!(stage="gmail_watch","Gmail beta enrollment not completed"); }
                return Err(e);
            }
        };
        let mut links=self.links.lock().await;
        let p=links.get(&key).filter(|p|p.expires>now() && p.d==d && p.a==a).ok_or(ErrKind::Invalid)?;
        if let Some(push_token) = &p.push_token {
            self.db.gmail_beta_activate(d,a,&email,push_token,&rt,base,exp,now(),invite.as_ref()).map_err(|_|ErrKind::Invalid)?;
        } else {
            if self.beta.is_some() {return Err(ErrKind::Invalid);}
            if listener.is_none() {
                self.db.gmail_ensure_watch(d, a, &email).map_err(|_| ErrKind::Invalid)?;
            }
            self.db.gmail_enroll(d, a, &email, &rt, base, exp, now()).map_err(|_| ErrKind::Invalid)?;
        }
        links.remove(&key);
        // Initial Google notification is a baseline, never mail to deliver. If something arrives in the race, periodic history catches it.
        Ok(())
    }
    pub(crate) async fn beta_action(&self, request: &http::Request<bytes::Bytes>) -> R<Value> {
        let gate = self.beta.as_ref().ok_or(ErrKind::Temporary)?;
        let (device, req)=gate.authorize(&self.db, request, now())?;
        let account = req.account.as_str();
        let known = || self.db.gmail_beta_approved(&device,account).map_err(|_|ErrKind::Temporary);
        let status = |enabled:bool, needs_invite:bool| serde_json::json!({"enabled":enabled,"needs_invite":needs_invite});
        // Once the code has been proved by this signed device, keep only a bounded,
        // in-memory retry lease. Never let another device, account, or expired code resume.
        let resume=if req.op=="status" || (req.op=="start" && req.invite.is_none()) {
            self.links.lock().await.values().find(|p|p.d==device && p.a==account && p.email==req.email && p.expires>now()).and_then(|p|p.invite.clone())
        } else {None};
        match req.op.as_str() {
            "status" if req.invite.is_none() && req.apns.is_none() && req.flow.is_none() && req.code.is_none() => {
                let can_retry=resume.is_some() && gate.check_invitation(&self.db,&device,&req,now(),resume.as_ref()).is_ok();
                Ok(status(self.db.gmail_enabled(&device,account),!known()? && !can_retry))
            },
            "start" if req.flow.is_none() && req.code.is_none() => {
                let email = mailbox_identity(&req.email).filter(|e| e==&req.email).ok_or(ErrKind::Invalid)?;
                let push = req.apns.as_ref().filter(|v|crate::gmail_beta::apns_token(v)).ok_or(ErrKind::Invalid)?;
                let invite=gate.check_invitation(&self.db,&device,&req,now(),resume.as_ref())?;
                let (flow,url)= self.start_inner(&device, account,Some(&email),Some(push.clone()),invite).await?;
                Ok(serde_json::json!({"flow":flow,"url":url}))
            }
            "finish" if req.invite.is_none() && req.apns.is_none() => {
                self.finish(&device,account,req.flow.as_deref().ok_or(ErrKind::Invalid)?,req.code.as_deref().ok_or(ErrKind::Invalid)?).await?;
                Ok(status(true,false))
            }
            "remove" if req.invite.is_none() && req.apns.is_none() && req.flow.is_none() && req.code.is_none() => {
                self.remove(&device,account).await?;
                self.db.gmail_beta_forget(&device,account).map_err(|_|ErrKind::Temporary)?;
                Ok(status(false,true))
            }
            _ => Err(ErrKind::Invalid),
        }
    }
    pub async fn webhook(&self, jwt: &str, body: &[u8]) -> R<()> {
        self.google.authenticate(jwt, now()).await?;
        if body.len() > 32768 {
            return Err(ErrKind::Invalid);
        }
        let v: Value = serde_json::from_slice(body).map_err(|_| ErrKind::Invalid)?;
        if v["subscription"] != self.google.cfg.subscription {
            return Err(ErrKind::Invalid);
        }
        let m = &v["message"];
        let id = required(m, "messageId")?;
        if id.len() > 128 {
            return Err(ErrKind::Invalid);
        }
        let data = required(m, "data")?;
        let bytes = STANDARD
            .decode(&data)
            .or_else(|_| B64.decode(&data))
            .map_err(|_| ErrKind::Invalid)?;
        let x: Value = serde_json::from_slice(&bytes).map_err(|_| ErrKind::Invalid)?;
        let h = history_id(&x["historyId"]).ok_or(ErrKind::Invalid)?;
        let email = required(&x, "emailAddress")?.to_lowercase();
        self.db
            .gmail_hint(&email, h, now())
            .map_err(|_| ErrKind::Temporary)?;
        self.wake.notify_one();
        Ok(())
    }
    pub async fn remove(&self, d: &str, a: &str) -> R<()> {
        self.links.lock().await.retain(|_, p| p.d != d || p.a != a);
        let _guard = self.upstream.lock().await;
        let bound = self.db.gmail_bound(d, a);
        // Obtain the short-lived cleanup material only for the last local grant;
        // local delivery is disabled even if Google is currently unavailable.
        let last = bound
            .as_ref()
            .filter(|(_, email)| self.db.gmail_members(email) == Some(1))
            .and_then(|(rev, _)| self.db.gmail_credential(rev).ok());
        self.db.gmail_remove(d, a).map_err(|_| ErrKind::Temporary)?;
        let cached = if let Some((rev, _)) = bound {
            self.access
                .lock()
                .await
                .remove(&rev)
                .filter(|t| t.expires > now() + 30)
                .map(|t| t.value)
        } else {
            None
        };
        if let Some(rt) = last {
            let token = match cached {
                Some(a) => Some(a),
                None => self
                    .google
                    .token(None, Some(&rt))
                    .await
                    .ok()
                    .and_then(|v| required(&v, "access_token").ok()),
            };
            if let Some(token) = token {
                let _ = self.google.stop(&token).await;
            }
        }
        Ok(())
    }
    pub fn run(self: Arc<Self>) {
        tokio::spawn(async move {
            loop {
                let now = now();
                self.links.lock().await.retain(|_, p| p.expires > now);
                self.access
                    .lock()
                    .await
                    .retain(|r, v| v.expires > now && self.db.gmail_active(r));
                self.process_due(now).await;
                tokio::select! {_=self.wake.notified()=>{},_=tokio::time::sleep(Duration::from_secs(12))=>{}}
            }
        });
    }
    async fn process_due(&self, now: i64) {
        if let Ok(grants) = self.db.gmail_grant_due(now) {
            for g in grants {
                match self.process(&g).await {
                    Ok(()) => {}
                    Err(ErrKind::Reauthorize) => {
                        self.access.lock().await.remove(&g.revision);
                        self.db.gmail_revoke_revision(&g.revision);
                        tracing::warn!("Gmail relay grant needs user reauthorization");
                    }
                    Err(ErrKind::AccessExpired) => {
                        self.access.lock().await.remove(&g.revision);
                        self.db.gmail_defer(&g.revision, now + 60);
                    }
                    Err(_) => self.db.gmail_defer(&g.revision, now + 90),
                }
            }
        }
    }
    async fn access(&self, g: &Grant) -> R<String> {
        if let Some(a) = self
            .access
            .lock()
            .await
            .get(&g.revision)
            .filter(|a| a.expires > now() + 60)
        {
            return Ok(a.value.clone());
        }
        let rt = self
            .db
            .gmail_credential(&g.revision)
            .map_err(|_| ErrKind::Invalid)?;
        let v = self.google.token(None, Some(&rt)).await?;
        let token = required(&v, "access_token")?;
        if let Some(rot) = v["refresh_token"].as_str() {
            if !rot.is_empty() && rot != rt {
                self.db
                    .gmail_rotate(&g.revision, rot)
                    .map_err(|_| ErrKind::Temporary)?;
            }
        }
        self.access.lock().await.insert(
            g.revision.clone(),
            Access {
                expires: now() + v["expires_in"].as_i64().unwrap_or(3600).clamp(60, 86400),
                value: token.clone(),
            },
        );
        Ok(token)
    }
    async fn process(&self, g: &Grant) -> R<()> {
        if !self
            .google
            .cfg
            .permits_mailbox(&g.device, &g.account, &g.email)
        {
            self.db.gmail_defer(&g.revision, now() + 86400);
            return Ok(());
        }
        let _guard = self.upstream.lock().await;
        if !self.db.gmail_active(&g.revision) {
            return Ok(());
        }
        let a = self.access(g).await?;
        let n = now();
        let start = g.cursor.parse::<u64>().map_err(|_| ErrKind::Invalid)?;
        // After expiry or an excessively long outage, establish a NEW baseline without alerting for backlogs.
        if g.expires <= n || n - g.renewed > 7 * 86400 {
            let (h, exp) = self.google.watch(&a, n).await?;
            self.db
                .gmail_renew(&g.revision, exp, n)
                .map_err(|_| ErrKind::Temporary)?;
            self.db
                .gmail_advance(g, h, n)
                .map_err(|_| ErrKind::Temporary)?;
            return Ok(());
        }
        if n - g.renewed >= 86400 || g.expires - n < 86400 {
            let (_, exp) = self.google.watch(&a, n).await?;
            self.db
                .gmail_renew(&g.revision, exp, n)
                .map_err(|_| ErrKind::Temporary)?;
        }
        let (high, arrived, preview) = match self.google.history_arrival(&a, start).await {
            Ok(v) => v,
            Err(ErrKind::Gone) => {
                let (h, exp) = self.google.watch(&a, n).await?;
                self.db
                    .gmail_renew(&g.revision, exp, n)
                    .map_err(|_| ErrKind::Temporary)?;
                (h, false, None)
            }
            Err(e) => return Err(e),
        };
        if arrived && high > start && self.db.gmail_active(&g.revision) {
            let targets = self
                .db
                .find_targets_by_provider_email("gmail", &g.email)
                .map_err(|_| ErrKind::Temporary)?;
            if let Some(mut t) = targets
                .into_iter()
                .find(|t| t.device.device_id == g.device && t.watch.account_id == g.account)
            {
                if self.beta.is_some() {
                    t.device.push_token = self.db.gmail_beta_token(&g.device).map_err(|_| ErrKind::Temporary)?;
                }
                let signal = WakeupSignal {
                    account_id: g.account.clone(),
                    provider: if self.beta.is_some() { "gmail-beta" } else { "gmail" }.into(),
                    cursor: Some(high.to_string()),
                    gmail_preview_id: if self.beta.is_some() {preview} else {None},
                };
                match self
                    .dispatcher
                    .dispatch_gmail(&self.db, &t.device, &signal)
                    .await
                {
                    DispatchOutcome::Sent | DispatchOutcome::Unregistered => {}
                    _ => return Err(ErrKind::Temporary),
                }
            }
        }
        self.db
            .gmail_advance(g, high, n)
            .map_err(|_| ErrKind::Temporary)?;
        Ok(())
    }
}

#[cfg(test)]
#[path = "gmail_relay_tests.rs"]
mod tests;
