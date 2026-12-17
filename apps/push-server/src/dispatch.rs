use crate::config::{ApnsConfig, FcmConfig};
use crate::db::{DeviceRecord, PushDb, PushPlatform};
use crate::jwt::{sign_apns_es256_jwt, sign_fcm_rs256_assertion};
use pebble_core::now_timestamp;
use serde::Serialize;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::Mutex;
use tracing::{info, warn};

const APNS_JWT_TTL_SECS: i64 = 50 * 60;
const COALESCE_WINDOW: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Serialize)]
pub struct WakeupSignal {
    pub account_id: String,
    pub provider: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gmail_preview_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DispatchOutcome {
    Sent,
    Coalesced,
    Unregistered,
    SkippedUnconfigured,
    Failed(String),
}

struct CachedToken {
    value: String,
    expires_at: i64,
}

/// Builds the privacy-preserving APNs payload:
/// - `apns-push-type: alert` + `mutable-content: 1` avoids iOS throttling of
///   pure silent pushes while waking `UNNotificationServiceExtension` to fetch
///   and decrypt the new mail locally.
pub fn build_apns_payload(signal: &WakeupSignal) -> serde_json::Value {
    // An old/no-detail delivery remains the same generic alert. The rich
    // opt-in path gives the iPhone a wakeup, never message text or counts.
    if signal.provider == "gmail-beta" {
        let opaque = signal.gmail_preview_id.as_ref().filter(|id|
            !id.is_empty() && id.len() <= 128 &&
                id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'));
        if let Some(id) = opaque.filter(|_| signal.account_id.len() == 64 &&
            signal.account_id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))) {
            return serde_json::json!({"aps": {
                "alert": {"title": "Pebble", "loc-key": "NEW_MAIL_FALLBACK_TITLE"},
                "mutable-content": 1, "sound": "default"
            }, "pebble_gmail_beta": {"v":1, "slot":signal.account_id, "message": id}});
        }
        return serde_json::json!({"aps": {
            "alert": {"loc-key": "NEW_MAIL_FALLBACK_TITLE"}, "sound": "default"
        }});
    }
    serde_json::json!({
        "aps": {
            "alert": {
                "loc-key": "NEW_MAIL_FALLBACK_TITLE"
            },
            "mutable-content": 1,
            "sound": "default"
        },
        "pebble": {
            "account_id": signal.account_id,
            "provider": signal.provider,
            "cursor": signal.cursor,
        }
    })
}

/// Builds the FCM HTTP v1 High-Priority Data-Only Message.
///
/// Deliberately omits the top-level `notification` block so Android always
/// invokes `PebbleFirebaseMessagingService.onMessageReceived` in the background
/// to fetch and decrypt the mail locally before displaying a rich notification.
pub fn build_fcm_payload(push_token: &str, signal: &WakeupSignal) -> serde_json::Value {
    let mut data = serde_json::Map::new();
    data.insert(
        "account_id".to_string(),
        serde_json::Value::String(signal.account_id.clone()),
    );
    data.insert(
        "provider".to_string(),
        serde_json::Value::String(signal.provider.clone()),
    );
    if let Some(cursor) = &signal.cursor {
        data.insert(
            "cursor".to_string(),
            serde_json::Value::String(cursor.clone()),
        );
    }

    serde_json::json!({
        "message": {
            "token": push_token,
            "android": {
                "priority": "HIGH"
            },
            "data": data
        }
    })
}

pub struct PushDispatcher {
    http: reqwest::Client,
    apns_http: reqwest::Client,
    apns: Option<ApnsConfig>,
    fcm: Option<FcmConfig>,
    apns_jwt_cache: Mutex<Option<CachedToken>>,
    fcm_token_cache: Mutex<Option<CachedToken>>,
    #[cfg(test)] pub(crate) gmail_fixture: Option<Mutex<Vec<serde_json::Value>>>,
    recent_sends: Mutex<HashMap<(String, String), Instant>>,
}

fn apns_transport() -> reqwest::ClientBuilder {
    reqwest::Client::builder().https_only(true).http2_prior_knowledge().timeout(Duration::from_secs(20))
}

impl PushDispatcher {
    pub fn new(apns: Option<ApnsConfig>, fcm: Option<FcmConfig>) -> Result<Self, String> {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(15))
            .build()
            .map_err(|e| format!("Failed to build push HTTP client: {e}"))?;
        let apns_http = apns_transport()
            .build().map_err(|_| "Failed to build APNs HTTP/2 client".to_string())?;
        Ok(Self {
            http,
            apns_http,
            apns,
            fcm,
            apns_jwt_cache: Mutex::new(None),
            fcm_token_cache: Mutex::new(None),
            #[cfg(test)] gmail_fixture:None,
            recent_sends: Mutex::new(HashMap::new()),
        })
    }

    /// Deduplicates bursts within a 5-second window per `(device_id, account_id)`.
    async fn should_coalesce(&self, device_id: &str, account_id: &str) -> bool {
        let mut guard = self.recent_sends.lock().await;
        let now = Instant::now();
        guard.retain(|_, ts| now.duration_since(*ts) < COALESCE_WINDOW * 4);
        let key = (device_id.to_string(), account_id.to_string());
        if let Some(last) = guard.get(&key) {
            if now.duration_since(*last) < COALESCE_WINDOW {
                return true;
            }
        }
        guard.insert(key, now);
        false
    }

    pub async fn dispatch(
        &self,
        db: &Arc<PushDb>,
        device: &DeviceRecord,
        signal: &WakeupSignal,
    ) -> DispatchOutcome {
        if self
            .should_coalesce(&device.device_id, &signal.account_id)
            .await
        {
            return DispatchOutcome::Coalesced;
        }

        self.send_and_record(db,device,signal).await
    }

    /// Gmail serializes durable per-grant cursor work; a failed send must not be mistaken for coalesced success.
    pub async fn dispatch_gmail(&self,db:&Arc<PushDb>,device:&DeviceRecord,signal:&WakeupSignal)->DispatchOutcome {
        #[cfg(test)] if let Some(out)=&self.gmail_fixture {
            out.lock().await.push(build_apns_payload(signal));return DispatchOutcome::Sent;
        }
        self.send_and_record(db,device,signal).await
    }
    async fn send_and_record(&self,db:&Arc<PushDb>,device:&DeviceRecord,signal:&WakeupSignal)->DispatchOutcome {
        let outcome = match device.platform {
            PushPlatform::Ios => self.send_apns(device, signal).await,
            PushPlatform::Android => self.send_fcm(device, signal).await,
        };

        if outcome == DispatchOutcome::Unregistered {
            info!(
                "Removing stale unregistered {} device", device.platform.as_str()
            );
            let _ = db.delete_device(&device.device_id);
        } else if let DispatchOutcome::Failed(ref err) = outcome {
            warn!(
                "Failed to dispatch {} push: {err}", device.platform.as_str()
            );
        }

        outcome
    }

    async fn get_apns_jwt(&self, cfg: &ApnsConfig) -> Result<String, String> {
        let now = now_timestamp();
        let mut cache = self.apns_jwt_cache.lock().await;
        if let Some(ref token) = *cache {
            if token.expires_at > now {
                return Ok(token.value.clone());
            }
        }
        let jwt = sign_apns_es256_jwt(&cfg.key_id, &cfg.team_id, &cfg.private_key_pem, now)?;
        *cache = Some(CachedToken {
            value: jwt.clone(),
            expires_at: now + APNS_JWT_TTL_SECS,
        });
        Ok(jwt)
    }

    async fn send_apns(&self, device: &DeviceRecord, signal: &WakeupSignal) -> DispatchOutcome {
        let Some(ref cfg) = self.apns else {
            return DispatchOutcome::SkippedUnconfigured;
        };
        let jwt = match self.get_apns_jwt(cfg).await {
            Ok(jwt) => jwt,
            Err(e) => return DispatchOutcome::Failed(e),
        };

        let host = if cfg.sandbox {
            "https://api.sandbox.push.apple.com"
        } else {
            "https://api.push.apple.com"
        };
        let url = format!("{host}/3/device/{}", device.push_token);
        let payload = build_apns_payload(signal);

        let mut request = self
            .apns_http
            .post(&url)
            .header("authorization", format!("bearer {jwt}"))
            .header("apns-topic", &device.bundle_id)
            .header("apns-push-type", "alert")
            .header("apns-priority", "10");
        if matches!(signal.provider.as_str(),"gmail"|"gmail-beta") {
            use sha2::{Digest,Sha256};
            request=request.header("apns-expiration",(now_timestamp()+60).to_string())
             .header("apns-collapse-id",hex::encode(Sha256::digest(signal.account_id.as_bytes())));
        }
        let resp=match request.json(&payload)
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => {
                // A reqwest Display error includes the /3/device/<token> URL.
                // Keep a bounded diagnosis, never that URL or any token.
                let phase = if e.is_timeout() { "timeout" } else if e.is_connect() { "connection/TLS" } else { "HTTP/2 transport" };
                return DispatchOutcome::Failed(format!("APNs network error: {phase}"));
            }
        };

        let status = resp.status();
        if status.is_success() {
            info!("APNs accepted notification");
            return DispatchOutcome::Sent;
        }
        let body = resp.text().await.unwrap_or_default();
        if status.as_u16() == 410
            || body.contains("Unregistered")
            || body.contains("BadDeviceToken")
        {
            DispatchOutcome::Unregistered
        } else {
            DispatchOutcome::Failed(format!("APNs {status}: {body}"))
        }
    }

    async fn get_fcm_access_token(&self, cfg: &FcmConfig) -> Result<String, String> {
        let now = now_timestamp();
        let mut cache = self.fcm_token_cache.lock().await;
        if let Some(ref token) = *cache {
            if token.expires_at > now + 300 {
                return Ok(token.value.clone());
            }
        }
        let assertion =
            sign_fcm_rs256_assertion(&cfg.client_email, &cfg.token_uri, &cfg.private_key_pem)?;
        let resp = self
            .http
            .post(&cfg.token_uri)
            .form(&[
                ("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"),
                ("assertion", assertion.as_str()),
            ])
            .send()
            .await
            .map_err(|e| format!("FCM OAuth2 token exchange error: {e}"))?;
        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            return Err(format!(
                "FCM OAuth2 token exchange failed ({status}): {text}"
            ));
        }
        let body: serde_json::Value = resp
            .json()
            .await
            .map_err(|e| format!("Invalid FCM OAuth2 response: {e}"))?;
        let access_token = body["access_token"]
            .as_str()
            .ok_or_else(|| "Missing access_token in FCM OAuth2 response".to_string())?
            .to_string();
        let expires_in = body["expires_in"].as_i64().unwrap_or(3600);
        *cache = Some(CachedToken {
            value: access_token.clone(),
            expires_at: now + expires_in,
        });
        Ok(access_token)
    }

    async fn send_fcm(&self, device: &DeviceRecord, signal: &WakeupSignal) -> DispatchOutcome {
        let Some(ref cfg) = self.fcm else {
            return DispatchOutcome::SkippedUnconfigured;
        };
        let access_token = match self.get_fcm_access_token(cfg).await {
            Ok(t) => t,
            Err(e) => return DispatchOutcome::Failed(e),
        };
        let url = format!(
            "https://fcm.googleapis.com/v1/projects/{}/messages:send",
            cfg.project_id
        );
        let payload = build_fcm_payload(&device.push_token, signal);
        let resp = match self
            .http
            .post(&url)
            .bearer_auth(&access_token)
            .json(&payload)
            .send()
            .await
        {
            Ok(r) => r,
            Err(e) => return DispatchOutcome::Failed(format!("FCM network error: {e}")),
        };
        let status = resp.status();
        if status.is_success() {
            return DispatchOutcome::Sent;
        }
        let body = resp.text().await.unwrap_or_default();
        if status.as_u16() == 404 || body.contains("UNREGISTERED") {
            DispatchOutcome::Unregistered
        } else {
            DispatchOutcome::Failed(format!("FCM {status}: {body}"))
        }
    }
}

#[cfg(test)]
mod transport_tests {
    #[tokio::test]
    async fn apns_test_peer_negotiates_h2_with_certificate_validation() {
        // Explicitly opt in to a generated local peer, never an Apple device.
        let Ok(port) = std::env::var("PEBBLE_LOCAL_H2_PORT") else { return; };
        let port: u16 = port.parse().unwrap();
        let ca = std::fs::read(std::env::var("PEBBLE_LOCAL_H2_CA").unwrap()).unwrap();
        let client = super::apns_transport().add_root_certificate(reqwest::Certificate::from_pem(&ca).unwrap()).build().unwrap();
        let response=client.post(format!("https://127.0.0.1:{port}/fixture")).body("{}").send().await.unwrap();
        assert_eq!(response.status(), reqwest::StatusCode::OK);
        assert_eq!(response.version(), reqwest::Version::HTTP_2);
    }
}
