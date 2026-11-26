use pebble_crypto::CryptoService;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct PushServerConfig {
    pub bind_addr: String,
    pub db_path: PathBuf,
    pub master_key_hex: String,
    pub apns: Option<ApnsConfig>,
    pub fcm: Option<FcmConfig>,
    pub gmail_webhook_token: Option<String>,
    pub outlook_webhook_secret: Option<String>,
}

#[derive(Debug, Clone)]
pub struct ApnsConfig {
    pub key_id: String,
    pub team_id: String,
    pub private_key_pem: String,
    pub sandbox: bool,
}

#[derive(Debug, Clone)]
pub struct FcmConfig {
    pub project_id: String,
    pub client_email: String,
    pub private_key_pem: String,
    pub token_uri: String,
}

#[derive(serde::Deserialize)]
struct FirebaseServiceAccount {
    project_id: String,
    client_email: String,
    private_key: String,
    #[serde(default = "default_google_token_uri")]
    token_uri: String,
}

fn default_google_token_uri() -> String {
    "https://oauth2.googleapis.com/token".to_string()
}

impl PushServerConfig {
    pub fn from_env() -> Result<Self, String> {
        let bind_addr =
            std::env::var("PUSH_BIND_ADDR").unwrap_or_else(|_| "0.0.0.0:8787".to_string());
        let db_path = PathBuf::from(
            std::env::var("PUSH_DB_PATH").unwrap_or_else(|_| "/data/push-server.db".to_string()),
        );
        let master_key_hex = std::env::var("PUSH_MASTER_KEY")
            .map_err(|_| "PUSH_MASTER_KEY (64-char hex 32-byte key) is required".to_string())?;
        // Fail fast on startup if master key is malformed.
        CryptoService::from_key_hex(&master_key_hex)
            .map_err(|e| format!("Invalid PUSH_MASTER_KEY: {e}"))?;

        let apns = load_apns_config()?;
        let fcm = load_fcm_config()?;

        Ok(Self {
            bind_addr,
            db_path,
            master_key_hex,
            apns,
            fcm,
            gmail_webhook_token: non_empty_env("GMAIL_WEBHOOK_TOKEN"),
            outlook_webhook_secret: non_empty_env("OUTLOOK_WEBHOOK_SECRET"),
        })
    }
}

fn non_empty_env(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

fn load_apns_config() -> Result<Option<ApnsConfig>, String> {
    let key_id = non_empty_env("APNS_KEY_ID");
    let team_id = non_empty_env("APNS_TEAM_ID");
    let pem = if let Some(inline) = non_empty_env("APNS_KEY_P8") {
        Some(inline)
    } else if let Some(path) = non_empty_env("APNS_KEY_P8_PATH") {
        Some(
            std::fs::read_to_string(&path)
                .map_err(|e| format!("Failed to read APNS_KEY_P8_PATH ({path}): {e}"))?,
        )
    } else {
        None
    };

    match (key_id, team_id, pem) {
        (Some(key_id), Some(team_id), Some(private_key_pem)) => {
            let sandbox = non_empty_env("APNS_SANDBOX")
                .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            Ok(Some(ApnsConfig {
                key_id,
                team_id,
                private_key_pem,
                sandbox,
            }))
        }
        (None, None, None) => Ok(None),
        _ => Err(
            "Incomplete APNs config: set APNS_KEY_ID, APNS_TEAM_ID, and APNS_KEY_P8_PATH (or APNS_KEY_P8)"
                .to_string(),
        ),
    }
}

fn load_fcm_config() -> Result<Option<FcmConfig>, String> {
    let raw = if let Some(inline) = non_empty_env("FCM_SERVICE_ACCOUNT_JSON") {
        Some(inline)
    } else if let Some(path) = non_empty_env("FCM_SERVICE_ACCOUNT_PATH") {
        Some(
            std::fs::read_to_string(&path)
                .map_err(|e| format!("Failed to read FCM_SERVICE_ACCOUNT_PATH ({path}): {e}"))?,
        )
    } else {
        None
    };

    let Some(json) = raw else {
        return Ok(None);
    };
    let parsed: FirebaseServiceAccount = serde_json::from_str(&json)
        .map_err(|e| format!("Invalid Firebase Service Account JSON: {e}"))?;
    Ok(Some(FcmConfig {
        project_id: parsed.project_id,
        client_email: parsed.client_email,
        private_key_pem: parsed.private_key,
        token_uri: parsed.token_uri,
    }))
}
