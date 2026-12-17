#[path="gmail_beta_store.rs"]
mod gmail_beta_store;
#[path="gmail_store.rs"]
mod gmail_store;
pub(crate) use gmail_store::Grant;
use pebble_core::now_timestamp;
use pebble_crypto::CryptoService;
use rand::RngCore;
use rusqlite::{params, Connection, OptionalExtension};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::sync::Mutex;

const WATCH_SECRET_PURPOSE: &str = "push_watches.secret";
pub(crate) const WATCH_INVENTORY_PAGE_SIZE: usize = 64;

pub(crate) fn valid_watch_inventory_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 512
        && !matches!(id, "." | "..")
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~'))
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PushPlatform {
    Ios,
    Android,
}

impl PushPlatform {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "ios" => Ok(Self::Ios),
            "android" => Ok(Self::Android),
            other => Err(format!(
                "Unsupported platform '{other}': only 'ios' (APNs) and 'android' (FCM) are allowed"
            )),
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Ios => "ios",
            Self::Android => "android",
        }
    }
}

#[derive(Debug, Clone)]
pub struct DeviceRecord {
    pub device_id: String,
    pub platform: PushPlatform,
    pub push_token: String,
    pub bundle_id: String,
}

#[derive(Debug, Clone)]
pub struct WatchRecord {
    pub account_id: String,
    pub provider: String,
    #[allow(dead_code)]
    pub email: String,
    pub cursor_state: Option<String>,
    pub encrypted_secret: Option<Vec<u8>>,
}

#[derive(Debug, Clone)]
pub struct WatchTarget {
    pub device: DeviceRecord,
    pub watch: WatchRecord,
}

pub struct PushDb {
    conn: Mutex<Connection>,
    crypto: CryptoService,
}

impl PushDb {
    pub fn open(path: &Path, crypto: CryptoService) -> Result<Self, String> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("Failed to create push DB directory: {e}"))?;
        }
        let conn =
            Connection::open(path).map_err(|e| format!("Failed to open push SQLite DB: {e}"))?;
        Self::init(conn, crypto)
    }

    #[cfg(test)]
    pub fn open_in_memory(crypto: CryptoService) -> Result<Self, String> {
        let conn = Connection::open_in_memory()
            .map_err(|e| format!("Failed to open in-memory push DB: {e}"))?;
        Self::init(conn, crypto)
    }

    fn init(conn: Connection, crypto: CryptoService) -> Result<Self, String> {
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS devices (
                device_id   TEXT PRIMARY KEY,
                secret_hash TEXT NOT NULL,
                platform    TEXT NOT NULL CHECK (platform IN ('ios', 'android')),
                push_token  TEXT NOT NULL,
                bundle_id   TEXT NOT NULL,
                updated_at  INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS watches (
                device_id        TEXT NOT NULL,
                account_id       TEXT NOT NULL,
                provider         TEXT NOT NULL CHECK (provider IN ('gmail', 'outlook', 'imap', 'pop3')),
                email            TEXT NOT NULL,
                encrypted_secret BLOB,
                cursor_state     TEXT,
                updated_at       INTEGER NOT NULL,
                PRIMARY KEY (device_id, account_id),
                FOREIGN KEY (device_id) REFERENCES devices(device_id) ON DELETE CASCADE
            );

            CREATE INDEX IF NOT EXISTS idx_watches_provider_email
                ON watches (provider, lower(email));
            ",
        )
        .map_err(|e| format!("Failed to initialize push DB schema: {e}"))?;

        Ok(Self {
            conn: Mutex::new(conn),
            crypto,
        })
    }

    /// Registers a new device or updates an existing device's push token.
    ///
    /// Existing devices MUST supply their current `existing_secret` so an
    /// attacker who guesses a `device_id` cannot hijack push delivery.
    pub fn register_device(
        &self,
        device_id: &str,
        platform: PushPlatform,
        push_token: &str,
        bundle_id: &str,
        existing_secret: Option<&str>,
    ) -> Result<String, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let existing_hash: Option<String> = conn
            .query_row(
                "SELECT secret_hash FROM devices WHERE device_id = ?1",
                [device_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|e| format!("DB query error: {e}"))?;

        let now = now_timestamp();
        match existing_hash {
            Some(stored_hash) => {
                let supplied = existing_secret
                    .filter(|s| verify_secret_hash(s, &stored_hash))
                    .ok_or_else(|| "Unauthorized device token rotation".to_string())?;
                conn.execute(
                    "UPDATE devices SET platform = ?2, push_token = ?3, bundle_id = ?4, updated_at = ?5 WHERE device_id = ?1",
                    params![device_id, platform.as_str(), push_token, bundle_id, now],
                )
                .map_err(|e| format!("DB update error: {e}"))?;
                Ok(supplied.to_string())
            }
            None => {
                let mut raw = [0u8; 32];
                rand::thread_rng().fill_bytes(&mut raw);
                let secret = hex::encode(raw);
                let secret_hash = hash_secret(&secret);
                conn.execute(
                    "INSERT INTO devices (device_id, secret_hash, platform, push_token, bundle_id, updated_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                    params![
                        device_id,
                        secret_hash,
                        platform.as_str(),
                        push_token,
                        bundle_id,
                        now
                    ],
                )
                .map_err(|e| format!("DB insert error: {e}"))?;
                Ok(secret)
            }
        }
    }

    pub fn authenticate_device(&self, device_id: &str, secret: &str) -> Result<bool, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let stored_hash: Option<String> = conn
            .query_row(
                "SELECT secret_hash FROM devices WHERE device_id = ?1",
                [device_id],
                |row| row.get(0),
            )
            .optional()
            .map_err(|e| format!("DB query error: {e}"))?;
        Ok(stored_hash
            .as_deref()
            .is_some_and(|hash| verify_secret_hash(secret, hash)))
    }

    pub fn delete_device(&self, device_id: &str) -> Result<bool, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let rows = conn
            .execute("DELETE FROM devices WHERE device_id = ?1", [device_id])
            .map_err(|e| format!("DB delete error: {e}"))?;
        Ok(rows > 0)
    }

    pub fn upsert_watch(
        &self,
        device_id: &str,
        account_id: &str,
        provider: &str,
        email: &str,
        cursor_state: Option<&str>,
        watch_secret_json: Option<&serde_json::Value>,
    ) -> Result<(), String> {
        let provider = provider.trim().to_ascii_lowercase();
        if !matches!(provider.as_str(), "gmail" | "outlook" | "imap" | "pop3") {
            return Err(format!("Unsupported watch provider '{provider}'"));
        }
        let record_id = format!("{device_id}:{account_id}");
        let encrypted_secret = match watch_secret_json {
            Some(val) => {
                let bytes = serde_json::to_vec(val)
                    .map_err(|e| format!("Failed to encode watch secret: {e}"))?;
                let cipher = self
                    .crypto
                    .encrypt_for(WATCH_SECRET_PURPOSE, &record_id, &bytes)
                    .map_err(|e| format!("Failed to encrypt watch secret: {e}"))?;
                Some(cipher)
            }
            None => None,
        };

        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        conn.execute(
            "INSERT INTO watches (device_id, account_id, provider, email, encrypted_secret, cursor_state, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(device_id, account_id) DO UPDATE SET
               provider = excluded.provider,
               email = excluded.email,
               encrypted_secret = COALESCE(excluded.encrypted_secret, watches.encrypted_secret),
               cursor_state = COALESCE(excluded.cursor_state, watches.cursor_state),
               updated_at = excluded.updated_at",
            params![
                device_id,
                account_id,
                provider,
                email.trim(),
                encrypted_secret,
                cursor_state,
                now_timestamp()
            ],
        )
        .map_err(|e| format!("DB upsert watch error: {e}"))?;
        Ok(())
    }

    pub fn list_watch_account_ids(
        &self,
        device_id: &str,
        after: Option<&str>,
    ) -> Result<Vec<String>, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let mut statement = conn
            .prepare(
                "SELECT account_id FROM watches WHERE device_id = ?1
             AND (?2 IS NULL OR account_id > ?2) ORDER BY account_id LIMIT ?3",
            )
            .map_err(|_| "Watch inventory is unavailable".to_string())?;
        let rows = statement
            .query_map(
                params![device_id, after, (WATCH_INVENTORY_PAGE_SIZE + 1) as i64],
                |row| row.get::<_, String>(0),
            )
            .map_err(|_| "Watch inventory is unavailable".to_string())?;
        let mut ids = Vec::new();
        for row in rows {
            let id = row.map_err(|_| "Watch inventory is unavailable".to_string())?;
            if !valid_watch_inventory_id(&id) {
                return Err("Watch inventory is unavailable".into());
            }
            ids.push(id);
        }
        Ok(ids)
    }

    pub fn delete_watch(&self, device_id: &str, account_id: &str) -> Result<bool, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let rows = conn
            .execute(
                "DELETE FROM watches WHERE device_id = ?1 AND account_id = ?2",
                params![device_id, account_id],
            )
            .map_err(|e| format!("DB delete watch error: {e}"))?;
        Ok(rows > 0)
    }

    pub fn decrypt_watch_secret(
        &self,
        device_id: &str,
        account_id: &str,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>, String> {
        let record_id = format!("{device_id}:{account_id}");
        self.crypto
            .decrypt_for(WATCH_SECRET_PURPOSE, &record_id, ciphertext)
            .map_err(|e| format!("Failed to decrypt watch secret: {e}"))
    }

    pub fn find_targets_by_provider_email(
        &self,
        provider: &str,
        email: &str,
    ) -> Result<Vec<WatchTarget>, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare(
                "SELECT d.device_id, d.platform, d.push_token, d.bundle_id,
                        w.account_id, w.provider, w.email, w.cursor_state, w.encrypted_secret
                 FROM watches w
                 JOIN devices d ON d.device_id = w.device_id
                 WHERE w.provider = ?1 AND lower(w.email) = lower(?2)",
            )
            .map_err(|e| format!("DB prepare error: {e}"))?;
        let rows = stmt
            .query_map(params![provider, email.trim()], row_to_target)
            .map_err(|e| format!("DB query error: {e}"))?;
        collect_targets(rows)
    }

    pub fn list_polling_targets(&self) -> Result<Vec<WatchTarget>, String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let mut stmt = conn
            .prepare(
                "SELECT d.device_id, d.platform, d.push_token, d.bundle_id,
                        w.account_id, w.provider, w.email, w.cursor_state, w.encrypted_secret
                 FROM watches w
                 JOIN devices d ON d.device_id = w.device_id
                 WHERE w.provider IN ('imap', 'pop3') AND w.encrypted_secret IS NOT NULL",
            )
            .map_err(|e| format!("DB prepare error: {e}"))?;
        let rows = stmt
            .query_map([], row_to_target)
            .map_err(|e| format!("DB query error: {e}"))?;
        collect_targets(rows)
    }

    pub fn update_watch_cursor(
        &self,
        device_id: &str,
        account_id: &str,
        cursor: &str,
    ) -> Result<(), String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        conn.execute(
            "UPDATE watches SET cursor_state = ?3, updated_at = ?4
             WHERE device_id = ?1 AND account_id = ?2",
            params![device_id, account_id, cursor, now_timestamp()],
        )
        .map_err(|e| format!("DB cursor update error: {e}"))?;
        Ok(())
    }

    pub fn stats(&self) -> Result<(u64, u64), String> {
        let conn = self
            .conn
            .lock()
            .map_err(|_| "DB lock poisoned".to_string())?;
        let devices: i64 = conn
            .query_row("SELECT COUNT(*) FROM devices", [], |r| r.get(0))
            .map_err(|e| format!("DB stats error: {e}"))?;
        let watches: i64 = conn
            .query_row("SELECT COUNT(*) FROM watches", [], |r| r.get(0))
            .map_err(|e| format!("DB stats error: {e}"))?;
        Ok((devices.max(0) as u64, watches.max(0) as u64))
    }
}

fn row_to_target(row: &rusqlite::Row<'_>) -> rusqlite::Result<WatchTarget> {
    let device_id: String = row.get(0)?;
    let platform_str: String = row.get(1)?;
    let platform = match platform_str.as_str() {
        "ios" => PushPlatform::Ios,
        _ => PushPlatform::Android,
    };
    Ok(WatchTarget {
        device: DeviceRecord {
            device_id: device_id.clone(),
            platform,
            push_token: row.get(2)?,
            bundle_id: row.get(3)?,
        },
        watch: WatchRecord {
            account_id: row.get(4)?,
            provider: row.get(5)?,
            email: row.get(6)?,
            cursor_state: row.get(7)?,
            encrypted_secret: row.get(8)?,
        },
    })
}

fn collect_targets(
    rows: rusqlite::MappedRows<'_, impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<WatchTarget>>,
) -> Result<Vec<WatchTarget>, String> {
    let mut out = Vec::new();
    for row in rows {
        out.push(row.map_err(|e| format!("DB row error: {e}"))?);
    }
    Ok(out)
}

fn hash_secret(secret: &str) -> String {
    let digest = Sha256::digest(secret.as_bytes());
    hex::encode(digest)
}

fn verify_secret_hash(secret: &str, expected_hex: &str) -> bool {
    let actual = hash_secret(secret);
    if actual.len() != expected_hex.len() {
        return false;
    }
    let mut diff = 0u8;
    for (a, b) in actual.bytes().zip(expected_hex.bytes()) {
        diff |= a ^ b;
    }
    diff == 0
}
