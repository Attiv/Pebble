//! SQLite helpers used only by explicitly-isolated Gmail beta mode.
use super::*;
const TOKEN_PURPOSE: &str = "push.gmail.beta.apns.v1";
impl PushDb {
    pub(crate) fn gmail_beta_setup(&self) -> Result<(), String> {
        self.conn.lock().map_err(|_|"beta store")?.execute_batch("
        CREATE TABLE IF NOT EXISTS gmail_beta_nonces_v1(
          device TEXT NOT NULL, nonce TEXT NOT NULL, used INTEGER NOT NULL, PRIMARY KEY(device,nonce));
        CREATE INDEX IF NOT EXISTS gmail_beta_nonces_used_v1 ON gmail_beta_nonces_v1(used);
        CREATE TABLE IF NOT EXISTS gmail_beta_invites_used_v1(hash TEXT PRIMARY KEY,expires INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS gmail_beta_devices_v1(
          device TEXT PRIMARY KEY, token BLOB NOT NULL,FOREIGN KEY(device) REFERENCES devices(device_id) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS gmail_beta_approved_v1(
          device TEXT NOT NULL,account TEXT NOT NULL,
          PRIMARY KEY(device,account),FOREIGN KEY(device,account) REFERENCES watches(device_id,account_id) ON DELETE CASCADE);
        ").map_err(|_|"beta store".into())
    }
    pub(crate) fn gmail_beta_nonce(
        &self,
        device: &str,
        nonce: &str,
        now: i64,
    ) -> Result<bool, String> {
        let mut c = self.conn.lock().map_err(|_| "beta store")?;
        let tx = c.transaction().map_err(|_| "beta store")?;
        // A future-skewed request may otherwise be replayed up to 180 seconds.
        tx.execute(
            "DELETE FROM gmail_beta_nonces_v1 WHERE used<=?1",
            [now - 240],
        )
        .map_err(|_| "beta store")?;
        let count: i64 = tx
            .query_row(
                "SELECT count(*) FROM gmail_beta_nonces_v1 WHERE device=?1 AND used>?2",
                params![device, now - 60],
                |r| r.get(0),
            )
            .map_err(|_| "beta store")?;
        if count >= 10 {
            return Ok(false);
        }
        let changed = tx
            .execute(
                "INSERT OR IGNORE INTO gmail_beta_nonces_v1 VALUES(?1,?2,?3)",
                params![device, nonce, now],
            )
            .map_err(|_| "beta store")?;
        tx.commit().map_err(|_| "beta store")?;
        Ok(changed == 1)
    }
    pub(crate) fn gmail_beta_invite_used(&self, digest: &str) -> Result<bool, String> {
        let c = self.conn.lock().map_err(|_| "beta store")?;
        c.query_row("SELECT 1 FROM gmail_beta_invites_used_v1 WHERE hash=?1", [digest], |r| r.get::<_,i64>(0))
            .optional().map(|row| row.is_some()).map_err(|_| "beta store".into())
    }
    pub(crate) fn gmail_beta_approved(&self, d: &str, a: &str) -> Result<bool, String> {
        let c = self.conn.lock().map_err(|_| "beta store")?;
        c.query_row(
            "SELECT 1 FROM gmail_beta_approved_v1 WHERE device=?1 AND account=?2",
            params![d, a],
            |r| r.get::<_, i64>(0),
        )
        .optional()
        .map(|x| x.is_some())
        .map_err(|_| "beta store".into())
    }
    pub(crate) fn gmail_beta_token(&self, d: &str) -> Result<String, String> {
        let cipher: Vec<u8> = self
            .conn
            .lock()
            .map_err(|_| "beta store")?
            .query_row(
                "SELECT token FROM gmail_beta_devices_v1 WHERE device=?1",
                [d],
                |r| r.get(0),
            )
            .map_err(|_| "beta store")?;
        let raw = self
            .crypto
            .decrypt_for(TOKEN_PURPOSE, d, &cipher)
            .map_err(|_| "beta crypto")?;
        String::from_utf8(raw).map_err(|_| "beta crypto".into())
    }
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn gmail_beta_activate(
        &self,
        d: &str,
        a: &str,
        email: &str,
        token: &str,
        refresh: &str,
        cursor: u64,
        exp: i64,
        now: i64,
        invitation: Option<&crate::gmail_beta::VerifiedInvite>,
    ) -> Result<(), String> {
        let revision = uuid::Uuid::new_v4().to_string();
        let token = self
            .crypto
            .encrypt_for(TOKEN_PURPOSE, d, token.as_bytes())
            .map_err(|_| "beta crypto")?;
        let refresh = self
            .crypto
            .encrypt_for(
                "push.gmail.metadata.offline.v1",
                &revision,
                refresh.as_bytes(),
            )
            .map_err(|_| "beta crypto")?;
        let mut c = self.conn.lock().map_err(|_| "beta store")?;
        let tx = c.transaction().map_err(|_| "beta store")?;
        let inherited:i64=tx.query_row("SELECT count(*) FROM devices d WHERE d.device_id=?1 AND NOT EXISTS (SELECT 1 FROM gmail_beta_devices_v1 b WHERE b.device=d.device_id)",[d],|r|r.get(0)).map_err(|_|"beta store")?;
        if inherited != 0 {
            return Err("refusing ordinary push device in beta".into());
        }
        // A single recognized Gmail cannot multiply a grant by case changes or a second device.
        let other:i64=tx.query_row("SELECT count(*) FROM watches WHERE lower(email)=?1 AND NOT(device_id=?2 AND account_id=?3)",params![email,d,a],|r|r.get(0)).map_err(|_|"beta store")?;
        if other != 0 {
            return Err("mailbox already allocated".into());
        }
        // Consume a bootstrap invitation only in the transaction that installs the verified grant.
        if let Some(invite) = invitation {
            if invite.expires <= now || tx.execute(
                "INSERT OR IGNORE INTO gmail_beta_invites_used_v1 VALUES(?1,?2)",
                params![invite.digest, invite.expires],
            ).map_err(|_| "beta store")? != 1 {
                return Err("beta invitation expired or already completed".into());
            }
        } else if tx.query_row(
            "SELECT 1 FROM gmail_beta_approved_v1 WHERE device=?1 AND account=?2",
            params![d,a], |r| r.get::<_,i64>(0),
        ).optional().map_err(|_| "beta store")?.is_none() {
            return Err("missing beta invitation".into());
        }
        tx.execute("INSERT OR IGNORE INTO devices(device_id,secret_hash,platform,push_token,bundle_id,updated_at) VALUES(?1,'no-bearer','ios','encrypted','com.vitta.pebble',?2)",params![d,now]).map_err(|_|"beta store")?;
        tx.execute("INSERT INTO gmail_beta_devices_v1 VALUES(?1,?2) ON CONFLICT(device) DO UPDATE SET token=excluded.token",params![d,token]).map_err(|_|"beta store")?;
        tx.execute("INSERT OR IGNORE INTO watches(device_id,account_id,provider,email,updated_at) VALUES(?1,?2,'gmail',?3,?4)",params![d,a,email,now]).map_err(|_|"beta store")?;
        if tx.execute("INSERT INTO gmail_push_grants_v1(device,account,email,revision,credential,cursor,expires,renewed,due,pending)
            SELECT device_id,account_id,lower(email),?4,?5,?6,?7,?8,?8+300,'0' FROM watches WHERE device_id=?1 AND account_id=?2 AND provider='gmail' AND lower(email)=?3
            ON CONFLICT(device,account) DO UPDATE SET revision=excluded.revision,credential=excluded.credential,cursor=excluded.cursor,expires=excluded.expires,renewed=excluded.renewed,due=excluded.due,pending='0'",
            params![d,a,email,revision,refresh,cursor.to_string(),exp,now]).map_err(|_|"beta store")? != 1 {return Err("wrong beta mailbox".into());}
        tx.execute(
            "INSERT OR IGNORE INTO gmail_beta_approved_v1 VALUES(?1,?2)",
            params![d, a],
        )
        .map_err(|_| "beta store")?;
        tx.commit().map_err(|_| "beta store".into())
    }
    pub(crate) fn gmail_beta_forget(&self, d: &str, a: &str) -> Result<(), String> {
        let mut c = self.conn.lock().map_err(|_| "beta store")?;
        let tx = c.transaction().map_err(|_| "beta store")?;
        tx.execute("DELETE FROM watches WHERE device_id=?1 AND account_id=?2 AND EXISTS(SELECT 1 FROM gmail_beta_approved_v1 WHERE device=?1 AND account=?2)",params![d,a]).map_err(|_|"beta store")?;
        tx.execute("DELETE FROM devices WHERE device_id=?1 AND EXISTS (SELECT 1 FROM gmail_beta_devices_v1 WHERE device=?1) AND NOT EXISTS (SELECT 1 FROM watches WHERE device_id=?1)",[d]).map_err(|_|"beta store")?;
        tx.commit().map_err(|_| "beta store".into())
    }
}
