//! Isolated, explicitly invited iOS devices only. No bearer registration and
//! no public invitation minting. Device proof covers the complete request.
use crate::{db::PushDb, gmail_google::ErrKind};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use http::Request;
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{collections::HashSet, path::Path};
use subtle::ConstantTimeEq;

pub(crate) const PATH: &str = "/v1/gmail/beta/device";
pub(crate) const MAX_REQUEST: usize = 4096;
const CLOCK_SKEW: i64 = 90;
pub(crate) fn hex_hash(v: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(v))
}
fn hex64(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub(crate) fn binding(device: &str, account: &str, email: &str) -> String {
    hex_hash(format!("pebble-invite-v2\0{device}\0{account}\0{email}"))
}
fn decode<const N: usize>(text: &str) -> Option<[u8; N]> {
    if text.len() != (N * 8).div_ceil(6) {
        return None;
    }
    let raw: [u8; N] = B64.decode(text).ok()?.try_into().ok()?;
    (B64.encode(raw) == text).then_some(raw)
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Action {
    pub op: String,
    pub account: String,
    pub email: String,
    #[serde(default)]
    pub invite: Option<String>,
    #[serde(default)]
    pub apns: Option<String>,
    #[serde(default)]
    pub flow: Option<String>,
    #[serde(default)]
    pub code: Option<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    device: String,
    account: String,
    binding: String,
    invite_hash: String,
    expires: i64,
}
#[derive(Clone)]
pub(crate) struct VerifiedInvite {
    pub digest: String,
    pub expires: i64,
}
pub(crate) struct Gate(Vec<Entry>);
impl Gate {
    pub(crate) fn load(file: &Path, bindings: &[String]) -> Result<Self, String> {
        let meta = std::fs::symlink_metadata(file).map_err(|_| "beta invites unreadable")?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if meta.permissions().mode() & 0o077 != 0 {
                return Err("beta invites must be owner-only".into());
            }
        }
        if !meta.is_file() || meta.len() > 4096 {
            return Err("invalid beta invite file".into());
        }
        let text = std::fs::read_to_string(file).map_err(|_| "beta invites unreadable")?;
        Self::parse(&text, bindings)
    }
    pub(crate) fn parse(text: &str, bindings: &[String]) -> Result<Self, String> {
        let rows: Vec<Entry> = serde_json::from_str(text).map_err(|_| "invalid beta invites")?;
        if rows.is_empty() || rows.len() > 3 || rows.len() != bindings.len() {
            return Err("one to three exact beta bindings required".into());
        }
        let (mut identities, mut codes, mut selected) =
            (HashSet::new(), HashSet::new(), HashSet::new());
        for row in &rows {
            if ![&row.device, &row.account, &row.binding, &row.invite_hash]
                .iter()
                .all(|v| hex64(v))
                || !bindings.contains(&row.binding)
                || !selected.insert(&row.binding)
                || !codes.insert(&row.invite_hash)
                || !identities.insert((&row.device, &row.account))
                || row.expires < 1
            {
                return Err("invalid or conflicting beta invite".into());
            }
        }
        Ok(Self(rows))
    }
    pub(crate) fn authorize(
        &self,
        db: &PushDb,
        req: &Request<bytes::Bytes>,
        now: i64,
    ) -> Result<(String, Action), ErrKind> {
        let h = |name: &str| req.headers().get(name)?.to_str().ok();
        let invalid = || ErrKind::Reauthorize;
        if req.uri().query().is_some() || req.body().len() > MAX_REQUEST {
            return Err(ErrKind::Invalid);
        }
        let key = h("x-pebble-beta-key")
            .and_then(decode::<32>)
            .ok_or_else(invalid)?;
        let device = hex_hash(key);
        if !self.0.iter().any(|r| r.device == device) {
            return Err(invalid());
        }
        let a: Action = serde_json::from_slice(req.body()).map_err(|_| ErrKind::Invalid)?;
        let bind = binding(&device, &a.account, &a.email);
        if !hex64(&a.account)
            || a.email.len() > 254
            || !self
                .0
                .iter()
                .any(|r| r.device == device && r.account == a.account && r.binding == bind)
        {
            return Err(invalid());
        }
        let ts = h("x-pebble-beta-timestamp")
            .and_then(|v| v.parse::<i64>().ok())
            .ok_or_else(invalid)?;
        if ts.abs_diff(now) > CLOCK_SKEW as u64 {
            return Err(invalid());
        }
        let nonce = h("x-pebble-beta-nonce")
            .filter(|v| decode::<16>(v).is_some())
            .ok_or_else(invalid)?;
        let sig = h("x-pebble-beta-signature")
            .and_then(decode::<64>)
            .ok_or_else(invalid)?;
        let proof = signed_message(req.uri().path(), ts, nonce, req.body());
        UnparsedPublicKey::new(&ED25519, key)
            .verify(proof.as_bytes(), &sig)
            .map_err(|_| invalid())?;
        if !db
            .gmail_beta_nonce(&device, nonce, now)
            .map_err(|_| ErrKind::Temporary)?
        {
            return Err(invalid());
        }
        Ok((device, a))
    }
    pub(crate) fn check_invitation(
        &self,
        db: &PushDb,
        device: &str,
        a: &Action,
        now: i64,
        resume: Option<&VerifiedInvite>,
    ) -> Result<Option<VerifiedInvite>, ErrKind> {
        if db.gmail_beta_approved(device, &a.account).map_err(|_| ErrKind::Temporary)? {
            return Ok(None);
        }
        let e = self.0.iter().find(|r| r.device == device && r.account == a.account)
            .ok_or(ErrKind::Reauthorize)?;
        let digest = if let Some(code) = a.invite.as_deref() {
            hex_hash(decode::<32>(code).ok_or(ErrKind::Reauthorize)?)
        } else {
            resume.filter(|r| r.expires == e.expires).ok_or(ErrKind::Reauthorize)?.digest.clone()
        };
        if now >= e.expires || e.expires - now > 86400
            || !bool::from(digest.as_bytes().ct_eq(e.invite_hash.as_bytes()))
            || db.gmail_beta_invite_used(&digest).map_err(|_| ErrKind::Temporary)? {
            return Err(ErrKind::Reauthorize);
        }
        Ok(Some(VerifiedInvite {digest, expires:e.expires}))
    }

}
pub(crate) fn signed_message(path: &str, ts: i64, nonce: &str, body: &[u8]) -> String {
    format!(
        "pebble-gmail-beta-v1\nPOST\n{path}\n{ts}\n{nonce}\n{}",
        hex_hash(body)
    )
}
pub(crate) fn apns_token(value: &str) -> bool {
    // The token size is variable; restrict format and resource use, not to exactly 32 bytes.
    (64..=256).contains(&value.len())
        && value.len() % 2 == 0
        && value.bytes().all(|x| x.is_ascii_hexdigit())
}
