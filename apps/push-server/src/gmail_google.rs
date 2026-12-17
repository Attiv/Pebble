//! Google transport: fixed TLS origins in production; only the three metadata
//! endpoints are exposed. The service cannot send, fetch a body or an attachment.
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use reqwest::{Client, Response, Url};
use ring::signature;
use serde_json::{json, Value};
use std::{sync::Arc, time::Duration};
use tokio::sync::Mutex;
pub const SCOPE: &str = "https://www.googleapis.com/auth/gmail.metadata";
const USER: &str = "https://gmail.googleapis.com/gmail/v1/users/me";
const TOKEN: &str = "https://oauth2.googleapis.com/token";
const KEYS: &str = "https://www.googleapis.com/oauth2/v3/certs";
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum ErrKind {
    Invalid,
    Temporary,
    Gone,
    AccessExpired,
    Reauthorize,
    RequiredScope,
}
pub type R<T> = Result<T, ErrKind>;
/// Closed categories only. Google response messages, URLs, account identity and
/// exchange credentials never become a diagnostic, header, or browser output.
#[derive(Clone,Copy,Debug,PartialEq)]
pub enum ProfileFailure {
    Transport, ApiDisabled, ScopeRejected, AuthExpired, Permission,
    RequestRejected, RateLimited, Upstream, MissingMailbox, Malformed,
}
impl ProfileFailure {
    pub fn reason(self) -> &'static str {
        match self {
            Self::Transport=>"transport", Self::ApiDisabled=>"api_not_enabled",
            Self::ScopeRejected=>"scope_rejected", Self::AuthExpired=>"auth_expired",
            Self::Permission=>"permission", Self::RequestRejected=>"request_rejected",
            Self::RateLimited=>"rate_limited", Self::Upstream=>"upstream_unavailable",
            Self::MissingMailbox=>"mailbox_identity_missing", Self::Malformed=>"malformed",
        }
    }
}

fn profile_result(status:u16,response:&Value)->Result<String,ProfileFailure> {
    use ProfileFailure::*;
    if (200..300).contains(&status) {
        return required(response,"emailAddress").ok()
            .and_then(|email| {
                let trimmed=email.trim();
                let (left,right)=trimmed.split_once('@')?;
                (!left.is_empty() && !right.is_empty() && !right.contains('@')
                    && trimmed.len()<=254 && !trimmed.chars().any(|x|x.is_whitespace()||x.is_control()))
                    .then(||trimmed.to_lowercase())
            }).ok_or(MissingMailbox);
    }
    let has_reason=|needles:&[&str]| ["details","errors"].iter().any(|delivery| {
        response["error"][*delivery].as_array().is_some_and(|v|v.iter().any(|item|
            item["reason"].as_str().is_some_and(|reason|needles.contains(&reason))))
    });
    Err(match status {
        401=>AuthExpired,
        403 if has_reason(&["SERVICE_DISABLED","accessNotConfigured","API_DISABLED"])=>ApiDisabled,
        403 if has_reason(&["ACCESS_TOKEN_SCOPE_INSUFFICIENT","insufficientPermissions"])=>ScopeRejected,
        403 if has_reason(&["rateLimitExceeded","userRateLimitExceeded","dailyLimitExceeded"])=>RateLimited,
        403=>Permission, 400|404=>RequestRejected, 429=>RateLimited,
        500..=599=>Upstream, _=>Malformed,
    })
}

pub fn history_id(v: &Value) -> Option<u64> {
    v.as_str()
        .and_then(|v| v.parse::<u64>().ok())
        .or(v.as_u64())
        .filter(|n| *n > 0)
}
pub fn required(v: &Value, key: &str) -> R<String> {
    v.get(key)
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty() && s.len() < 16384)
        .map(str::to_owned)
        .ok_or(ErrKind::Invalid)
}
pub async fn response_json(mut r: Response) -> R<Value> {
    let status = r.status().as_u16();
    if status == 404 {
        return Err(ErrKind::Gone);
    }
    if status == 401 {
        return Err(ErrKind::AccessExpired);
    }
    if status == 403 || status == 429 || status >= 500 {
        return Err(ErrKind::Temporary);
    }
    let mut body = Vec::new();
    while let Some(b) = r.chunk().await.map_err(|_| ErrKind::Temporary)? {
        if body.len() + b.len() > 512 * 1024 {
            return Err(ErrKind::Temporary);
        }
        body.extend(b);
    }
    if status == 400
        && serde_json::from_slice::<Value>(&body)
            .ok()
            .is_some_and(|v| v["error"] == "invalid_grant")
    {
        return Err(ErrKind::Reauthorize);
    }
    if !(200..300).contains(&status) {
        return Err(ErrKind::Invalid);
    }
    serde_json::from_slice(&body).map_err(|_| ErrKind::Invalid)
}
#[derive(Clone)]
pub struct Config {
    pub origin: String,
    pub topic: String,
    pub subscription: String,
    pub signer: String,
    pub signer_sub: String,
    pub pilot: String,
    pub invite_bindings: Vec<String>,
    #[cfg(test)]
    pub additional_test_pilot: Option<String>,
    pub client: String,
    pub secret: String,
}
fn valid_binding(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub(crate) fn parse_invite_bindings(text: &str) -> Result<Vec<String>, String> {
    let mut list = Vec::new();
    for line in text.lines() {
        let entry = line.trim();
        if entry.is_empty() {
            continue;
        }
        if !valid_binding(entry) || list.len() >= 3 || list.iter().any(|s| s == entry) {
            return Err("expected one to three unique invite bindings".into());
        }
        list.push(entry.to_owned());
    }
    if list.is_empty() {
        return Err("invite bindings required".into());
    }
    Ok(list)
}
impl Config {
    pub fn load() -> Result<Option<Self>, String> {
        let env = |k: &str| {
            std::env::var(k)
                .ok()
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| format!("{k} required"))
        };
        if std::env::var("GMAIL_WATCH_ENABLED").as_deref() != Ok("1") {
            return Ok(None);
        }
        let origin = env("GMAIL_RELAY_ORIGIN")?;
        let o = Url::parse(&origin).map_err(|_| "GMAIL_RELAY_ORIGIN invalid")?;
        if o.scheme() != "https" || o.origin().ascii_serialization() != origin {
            return Err("GMAIL_RELAY_ORIGIN must be an HTTPS origin".into());
        }
        let topic = env("GMAIL_WATCH_TOPIC")?;
        let subscription = env("GMAIL_PUSH_SUBSCRIPTION")?;
        let project = env("GMAIL_WATCH_PROJECT")?;
        let valid = |s: &str, kind: &str| {
            s.strip_prefix(&format!("projects/{project}/{kind}/"))
                .is_some_and(|p| {
                    !p.is_empty()
                        && p.len() <= 255
                        && p.bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b"-_.~+".contains(&b))
                })
        };
        if !valid(&topic, "topics") || !valid(&subscription, "subscriptions") {
            return Err("Gmail resources must belong to configured project".into());
        }
        let signer = env("GMAIL_PUSH_SERVICE_ACCOUNT")?;
        if !signer.ends_with(&format!("@{project}.iam.gserviceaccount.com")) {
            return Err("invalid Pub/Sub push identity".into());
        }
        let signer_sub = env("GMAIL_PUSH_SERVICE_ACCOUNT_SUB")?;
        if !(6..=32).contains(&signer_sub.len()) || !signer_sub.bytes().all(|b| b.is_ascii_digit())
        {
            return Err("invalid immutable push identity ID".into());
        }
        let client = env("GMAIL_RELAY_OAUTH_CLIENT_ID")?;
        if !client.ends_with(".apps.googleusercontent.com") {
            return Err("invalid server OAuth client".into());
        }
        let path = env("GMAIL_RELAY_OAUTH_SECRET_FILE")?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let m = std::fs::metadata(&path)
                .map_err(|_| "cannot inspect protected web client secret")?;
            if !m.is_file() || m.len() > 4096 || m.permissions().mode() & 0o077 != 0 {
                return Err("web client secret file must be owner-only".into());
            }
        }
        let secret = std::fs::read_to_string(path)
            .map_err(|_| "cannot read protected web client secret")?
            .trim()
            .to_owned();
        if secret.is_empty() {
            return Err("empty web client secret".into());
        }
        let pilot = std::env::var("GMAIL_PILOT_BINDING_SHA256").unwrap_or_default();
        let invite_file = std::env::var("GMAIL_INVITE_BINDINGS_FILE").unwrap_or_default();
        let invite_bindings = if invite_file.is_empty() {
            if !valid_binding(&pilot) {
                return Err("single pilot binding required".into());
            }
            vec![]
        } else {
            if !pilot.is_empty() {
                return Err("configure exactly one Gmail enrollment mode".into());
            }
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let m = std::fs::symlink_metadata(&invite_file)
                    .map_err(|_| "cannot inspect private invite bindings")?;
                if !m.is_file() || m.len() > 1024 || m.permissions().mode() & 0o077 != 0 {
                    return Err("invite bindings must be a private, regular file".into());
                }
            }
            let text = std::fs::read_to_string(&invite_file)
                .map_err(|_| "cannot read private invite bindings")?;
            parse_invite_bindings(&text)?
        };
        Ok(Some(Self {
            pilot,
            invite_bindings,
            #[cfg(test)]
            additional_test_pilot: None,
            origin,
            topic,
            subscription,
            signer,
            signer_sub,
            client,
            secret,
        }))
    }
    pub fn permits(&self, device: &str, account: &str) -> bool {
        use sha2::{Digest, Sha256};
        let binding = hex::encode(Sha256::digest(
            format!("pebble-pilot-v1\0{device}\0{account}").as_bytes(),
        ));
        #[cfg(test)]
        if self.additional_test_pilot.as_ref() == Some(&binding) {
            return true;
        }
        self.pilot == binding
    }
    pub fn permits_mailbox(&self, device: &str, account: &str, email: &str) -> bool {
        use sha2::{Digest, Sha256};
        if self.invite_bindings.is_empty() {
            return self.permits(device, account);
        }
        let normalized = email.to_lowercase();
        let checksum = hex::encode(Sha256::digest(
            format!("pebble-invite-v2\0{device}\0{account}\0{normalized}").as_bytes(),
        ));
        self.invite_bindings.contains(&checksum)
    }
    pub fn callback(&self) -> String {
        format!("{}/v1/gmail/oauth/callback", self.origin)
    }
    pub fn audience(&self) -> String {
        format!("{}/v1/webhooks/gmail", self.origin)
    }
}
pub struct Google {
    pub cfg: Config,
    http: Client,
    base: String,
    token: String,
    keys: String,
    cache: Arc<Mutex<(i64, Value)>>,
}
impl Google {
    pub fn new(cfg: Config) -> R<Self> {
        let http = Client::builder()
            .https_only(true)
            .redirect(reqwest::redirect::Policy::none())
            .timeout(Duration::from_secs(12))
            .build()
            .map_err(|_| ErrKind::Invalid)?;
        Ok(Self {
            cfg,
            http,
            base: USER.into(),
            token: TOKEN.into(),
            keys: KEYS.into(),
            cache: Arc::new(Mutex::new((0, Value::Null))),
        })
    }
    #[cfg(test)]
    pub fn fixture(mut self, base: &str) -> Self {
        self.http = Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        self.base = format!("{base}/gmail");
        self.token = format!("{base}/token");
        self.keys = format!("{base}/keys");
        self
    }
    pub fn login(&self, state: &str, challenge: &str) -> String {
        let mut u = Url::parse("https://accounts.google.com/o/oauth2/v2/auth").unwrap();
        u.query_pairs_mut()
            .append_pair("response_type", "code")
            .append_pair("client_id", &self.cfg.client)
            .append_pair("redirect_uri", &self.cfg.callback())
            .append_pair("scope", SCOPE)
            .append_pair("access_type", "offline")
            .append_pair("prompt", "consent select_account")
            .append_pair("state", state)
            .append_pair("code_challenge", challenge)
            .append_pair("code_challenge_method", "S256");
        u.to_string()
    }
    pub async fn token(&self, code: Option<(&str, &str)>, refresh: Option<&str>) -> R<Value> {
        let cb = self.cfg.callback();
        let mut f = vec![
            ("client_id", self.cfg.client.as_str()),
            ("client_secret", self.cfg.secret.as_str()),
        ];
        if let Some((c, v)) = code {
            f.extend([
                ("grant_type", "authorization_code"),
                ("code", c),
                ("code_verifier", v),
                ("redirect_uri", cb.as_str()),
            ]);
        } else {
            f.extend([
                ("grant_type", "refresh_token"),
                ("refresh_token", refresh.ok_or(ErrKind::Invalid)?),
            ]);
        }
        let v = response_json(
            self.http
                .post(&self.token)
                .form(&f)
                .send()
                .await
                .map_err(|_| ErrKind::Temporary)?,
        )
        .await?;
        if let Some(scope) = v["scope"].as_str() {
            if scope.split_ascii_whitespace().collect::<Vec<_>>() != [SCOPE] {
                return Err(ErrKind::RequiredScope);
            }
        } else if code.is_some() {
            return Err(ErrKind::RequiredScope);
        }
        Ok(v)
    }
    pub async fn email(&self, token: &str) -> Result<String,ProfileFailure> {
        let mut response=self.http.get(format!("{}/profile",self.base))
            .bearer_auth(token).query(&[("fields","emailAddress")])
            .send().await.map_err(|_|ProfileFailure::Transport)?;
        let status=response.status().as_u16();
        let mut body=Vec::new();
        while let Some(part)=response.chunk().await.map_err(|_|ProfileFailure::Transport)? {
            if body.len()+part.len()>32*1024 { return Err(ProfileFailure::Malformed); }
            body.extend(part);
        }
        let value=serde_json::from_slice::<Value>(&body).unwrap_or(Value::Null);
        profile_result(status,&value)
    }
    pub async fn watch(&self, a: &str, now: i64) -> R<(u64, i64)> {
        let r=self.http.post(format!("{}/watch",self.base)).bearer_auth(a).json(&json!({"topicName":self.cfg.topic,"labelIds":["INBOX"],"labelFilterBehavior":"include"})).send().await.map_err(|_|ErrKind::Temporary)?;
        let v = response_json(r).await?;
        let h = history_id(&v["historyId"]).ok_or(ErrKind::Invalid)?;
        let exp = required(&v, "expiration")?
            .parse::<i64>()
            .map_err(|_| ErrKind::Invalid)?
            / 1000;
        if exp <= now + 60 {
            return Err(ErrKind::Invalid);
        }
        Ok((h, exp))
    }
    pub async fn stop(&self, a: &str) -> R<()> {
        let r = self
            .http
            .post(format!("{}/stop", self.base))
            .bearer_auth(a)
            .send()
            .await
            .map_err(|_| ErrKind::Temporary)?;
        if r.status().is_success() {
            Ok(())
        } else {
            Err(ErrKind::Temporary)
        }
    }
    #[cfg(test)]
    pub async fn history(&self, a: &str, start: u64) -> R<(u64, bool)> {
        self.history_arrival(a,start).await.map(|(high,arrived,_)| (high,arrived))
    }
    /// Only an opaque Gmail message ID leaves the history scan. The relay
    /// neither requests nor learns From, Subject, snippets or body.
    pub async fn history_arrival(&self, a: &str, start: u64) -> R<(u64, bool, Option<String>)> {
        let mut page = None::<String>;
        let mut arrived = false;
        let mut newest: Option<(u64,String)> = None;
        let mut high = start;
        for _ in 0..32 {
            let mut q = vec![
                ("startHistoryId", start.to_string()),
                ("historyTypes", "messageAdded".into()),
                ("labelId", "INBOX".into()),
                ("maxResults", "250".into()),
                (
                    "fields",
                    "historyId,nextPageToken,history(id,messagesAdded(message(id,labelIds)))"
                        .into(),
                ),
            ];
            if let Some(t) = &page {
                q.push(("pageToken", t.clone()))
            }
            let r = self
                .http
                .get(format!("{}/history", self.base))
                .bearer_auth(a)
                .query(&q)
                .send()
                .await
                .map_err(|_| ErrKind::Temporary)?;
            let v = response_json(r).await?;
            for h in v["history"].as_array().into_iter().flatten() {
                let hid = history_id(&h["id"]).ok_or(ErrKind::Invalid)?;
                if hid <= start {
                    continue;
                }
                for added in h["messagesAdded"].as_array().into_iter().flatten() {
                    let m = &added["message"];
                    if !m["id"].as_str().is_some_and(|t| !t.is_empty()) {
                        return Err(ErrKind::Invalid);
                    }
                    // Gmail's reduced history message can omit labelIds. Confirm via id + labels only.
                    let labels = if m["labelIds"].is_array() {
                        m["labelIds"].clone()
                    } else {
                        let id = m["id"].as_str().unwrap();
                        if !id
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                        {
                            return Err(ErrKind::Invalid);
                        }
                        let r = self
                            .http
                            .get(format!("{}/messages/{}", self.base, id))
                            .bearer_auth(a)
                            .query(&[("format", "minimal"), ("fields", "id,labelIds")])
                            .send()
                            .await
                            .map_err(|_| ErrKind::Temporary)?;
                        match response_json(r).await {
                            Ok(m) => m["labelIds"].clone(),
                            Err(ErrKind::Gone) => continue,
                            Err(e) => return Err(e),
                        }
                    };
                    let has = |l: &str| {
                        labels
                            .as_array()
                            .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(l)))
                    };
                    if has("INBOX") && !has("DRAFT") && !has("TRASH") && !has("SPAM") {
                        arrived = true;
                        let id = m["id"].as_str().unwrap();
                        if id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                            && newest.as_ref().is_none_or(|(prior,previous)| hid > *prior || (hid == *prior && id > previous.as_str())) {
                            newest = Some((hid,id.to_owned()));
                        }
                    }
                }
            }
            high = high.max(history_id(&v["historyId"]).ok_or(ErrKind::Invalid)?);
            page = v["nextPageToken"].as_str().map(str::to_owned);
            if page.is_none() {
                return Ok((high, arrived, newest.map(|(_,id)| id)));
            }
        }
        Err(ErrKind::Gone)
    }
    pub async fn authenticate(&self, jwt: &str, now: i64) -> R<()> {
        if jwt.len() > 8192 {
            return Err(ErrKind::Invalid);
        }
        let parts: Vec<_> = jwt.split('.').collect();
        if parts.len() != 3 {
            return Err(ErrKind::Invalid);
        }
        let decode = |v: &str| -> R<Value> {
            serde_json::from_slice(&B64.decode(v).map_err(|_| ErrKind::Invalid)?)
                .map_err(|_| ErrKind::Invalid)
        };
        let header = decode(parts[0])?;
        if header["alg"] != "RS256" {
            return Err(ErrKind::Invalid);
        }
        let kid = required(&header, "kid")?;
        let mut cache = self.cache.lock().await;
        if cache.1.is_null()
            || now - cache.0 >= 600
            || (now - cache.0 >= 60
                && !cache.1["keys"]
                    .as_array()
                    .is_some_and(|v| v.iter().any(|k| k["kid"] == kid)))
        {
            let r = self
                .http
                .get(&self.keys)
                .send()
                .await
                .map_err(|_| ErrKind::Temporary)?;
            *cache = (now, response_json(r).await?);
        }
        let jwk = cache.1["keys"]
            .as_array()
            .and_then(|v| {
                v.iter().find(|k| {
                    k["kid"] == kid && k["kty"] == "RSA" && k["alg"] == "RS256" && k["use"] == "sig"
                })
            })
            .ok_or(ErrKind::Invalid)?;
        let n = B64
            .decode(required(jwk, "n")?)
            .map_err(|_| ErrKind::Invalid)?;
        let e = B64
            .decode(required(jwk, "e")?)
            .map_err(|_| ErrKind::Invalid)?;
        drop(cache);
        let sig = B64.decode(parts[2]).map_err(|_| ErrKind::Invalid)?;
        signature::RsaPublicKeyComponents { n: &n, e: &e }
            .verify(
                &signature::RSA_PKCS1_2048_8192_SHA256,
                format!("{}.{}", parts[0], parts[1]).as_bytes(),
                &sig,
            )
            .map_err(|_| ErrKind::Invalid)?;
        let c = decode(parts[1])?;
        let iat = c["iat"].as_i64().ok_or(ErrKind::Invalid)?;
        let exp = c["exp"].as_i64().ok_or(ErrKind::Invalid)?;
        if !matches!(
            c["iss"].as_str(),
            Some("accounts.google.com" | "https://accounts.google.com")
        ) || c["aud"] != self.cfg.audience()
            || c["email"] != self.cfg.signer
            || c["email_verified"] != true
            || c["sub"] != self.cfg.signer_sub
            || iat > now + 60
            || exp <= now
            || iat < now - 3660
            || exp.saturating_sub(iat) > 3660
            || exp <= iat
        {
            return Err(ErrKind::Invalid);
        }
        Ok(())
    }
}

#[cfg(test)]
mod profile_failures {
    use super::*;
    #[test]
    fn identity_endpoint_never_echoes_provider_or_user_data() {
        use ProfileFailure::*;
        assert_eq!(profile_result(200,&json!({"emailAddress":" Synthetic@example.invalid "})),Ok("synthetic@example.invalid".into()));
        assert_eq!(profile_result(200,&json!({"emailAddress":"not an email"})),Err(MissingMailbox));
        assert_eq!(profile_result(403,&json!({"error":{"details":[{"reason":"SERVICE_DISABLED","metadata":{"consumer":"do-not-output"}}]}})),Err(ApiDisabled));
        assert_eq!(profile_result(403,&json!({"error":{"errors":[{"reason":"insufficientPermissions"}]}})),Err(ScopeRejected));
        assert_eq!(profile_result(403,&json!({"error":{"message":"do-not-output"}})),Err(Permission));
        assert_eq!(profile_result(401,&Value::Null),Err(AuthExpired));
        assert_eq!(profile_result(400,&Value::Null),Err(RequestRejected));
        assert_eq!(profile_result(429,&Value::Null),Err(RateLimited));
        assert_eq!(profile_result(503,&Value::Null),Err(Upstream));
    }
}
