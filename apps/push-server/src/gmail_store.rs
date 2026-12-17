//! Device-bound, independently consented Google metadata grants. This schema is
//! created only when the Gmail relay is explicitly enabled, never by default.
use super::*;
const PURPOSE: &str = "push.gmail.metadata.offline.v1";
pub(crate) struct Grant {
    pub device: String,
    pub account: String,
    pub email: String,
    pub revision: String,
    pub cursor: String,
    pub expires: i64,
    pub renewed: i64,
    #[cfg(test)]
    pub pending: String,
}
impl PushDb {
    pub(crate) fn gmail_setup(&self) -> Result<(), String> {
        self.conn.lock().map_err(|_|"store")?.execute_batch("
 CREATE TABLE IF NOT EXISTS gmail_push_grants_v1 (
 device TEXT NOT NULL,account TEXT NOT NULL,email TEXT NOT NULL,revision TEXT NOT NULL UNIQUE, credential BLOB NOT NULL,
 cursor TEXT NOT NULL, expires INTEGER NOT NULL, renewed INTEGER NOT NULL, due INTEGER NOT NULL, pending TEXT NOT NULL DEFAULT '0',
 PRIMARY KEY(device,account),FOREIGN KEY(device,account) REFERENCES watches(device_id,account_id) ON DELETE CASCADE);
 CREATE INDEX IF NOT EXISTS gmail_push_due_v1 ON gmail_push_grants_v1(due);
 CREATE INDEX IF NOT EXISTS gmail_push_email_v1 ON gmail_push_grants_v1(email);
 CREATE TRIGGER IF NOT EXISTS gmail_push_identity_v1 AFTER UPDATE OF provider,email ON watches
 WHEN OLD.provider!=NEW.provider OR lower(OLD.email)!=lower(NEW.email)
 BEGIN DELETE FROM gmail_push_grants_v1 WHERE device=OLD.device_id AND account=OLD.account_id; END;
 ").map_err(|_|"store".into())
    }
    pub(crate) fn gmail_email(&self, d: &str, a: &str) -> Option<String> {
        self.conn.lock().ok()?.query_row("SELECT lower(email) FROM watches WHERE device_id=? AND account_id=? AND provider='gmail'",[d,a],|r|r.get(0)).ok()
    }
    pub(crate) fn gmail_ensure_watch(&self, d: &str, a: &str, email: &str) -> Result<(), String> {
        self.conn.lock().map_err(|_| "store")?.execute(
            "INSERT OR IGNORE INTO watches(device_id,account_id,provider,email,updated_at) VALUES(?1,?2,'gmail',?3,?4)",
            params![d,a,email,pebble_core::now_timestamp()],
        ).map_err(|_|"store".to_owned())?;
        Ok(())
    }
    pub(crate) fn gmail_enroll(
        &self,
        d: &str,
        a: &str,
        email: &str,
        refresh: &str,
        cursor: u64,
        exp: i64,
        now: i64,
    ) -> Result<(), String> {
        let rev = uuid::Uuid::new_v4().to_string();
        let cipher = self
            .crypto
            .encrypt_for(PURPOSE, &rev, refresh.as_bytes())
            .map_err(|_| "crypto")?;
        let changed=self.conn.lock().map_err(|_|"store")?.execute("INSERT INTO gmail_push_grants_v1(device,account,email,revision,credential,cursor,expires,renewed,due,pending)
 SELECT device_id,account_id,lower(email),?4,?5,?6,?7,?8,?8+300,'0' FROM watches WHERE device_id=?1 AND account_id=?2 AND provider='gmail' AND lower(email)=?3
 ON CONFLICT(device,account) DO UPDATE SET email=excluded.email,revision=excluded.revision,credential=excluded.credential,cursor=excluded.cursor,expires=excluded.expires,renewed=excluded.renewed,due=excluded.due,pending='0'",
 params![d,a,email,rev,cipher,cursor.to_string(),exp,now]).map_err(|_|"store")?;
        if changed == 1 {
            Ok(())
        } else {
            Err("wrong mailbox".into())
        }
    }
    pub(crate) fn gmail_bound(&self, d: &str, a: &str) -> Option<(String, String)> {
        self.conn
            .lock()
            .ok()?
            .query_row(
                "SELECT revision,email FROM gmail_push_grants_v1 WHERE device=? AND account=?",
                [d, a],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .ok()
    }
    pub(crate) fn gmail_members(&self, email: &str) -> Option<i64> {
        self.conn
            .lock()
            .ok()?
            .query_row(
                "SELECT count(*) FROM gmail_push_grants_v1 WHERE email=?",
                [email],
                |r| r.get(0),
            )
            .ok()
    }
    pub(crate) fn gmail_device_accounts(&self, d: &str) -> Vec<String> {
        let Ok(c) = self.conn.lock() else {
            return vec![];
        };
        let Ok(mut q) = c.prepare("SELECT account FROM gmail_push_grants_v1 WHERE device=?") else {
            return vec![];
        };
        let Ok(rows) = q.query_map([d], |r| r.get(0)) else {
            return vec![];
        };
        rows.flatten().collect()
    }
    pub(crate) fn gmail_enabled(&self, d: &str, a: &str) -> bool {
        self.conn.lock().ok().is_some_and(|c| {
            c.query_row(
                "SELECT 1 FROM gmail_push_grants_v1 WHERE device=? AND account=?",
                [d, a],
                |r| r.get::<_, i64>(0),
            )
            .is_ok()
        })
    }
    pub(crate) fn gmail_grant_due(&self, now: i64) -> Result<Vec<Grant>, String> {
        let conn = self.conn.lock().map_err(|_| "store")?;
        let mut q=conn.prepare("SELECT device,account,email,revision,cursor,expires,renewed,pending FROM gmail_push_grants_v1 WHERE due<=? ORDER BY due LIMIT 24").map_err(|_|"store")?;
        let rows = q
            .query_map([now], |r| {
                Ok(Grant {
                    device: r.get(0)?,
                    account: r.get(1)?,
                    email: r.get(2)?,
                    revision: r.get(3)?,
                    cursor: r.get(4)?,
                    expires: r.get(5)?,
                    renewed: r.get(6)?,
                    #[cfg(test)]
                    pending: r.get(7)?,
                })
            })
            .map_err(|_| "store")?;
        rows.collect::<Result<Vec<_>, _>>()
            .map_err(|_| "store".into())
    }
    pub(crate) fn gmail_credential(&self, rev: &str) -> Result<String, String> {
        let enc: Vec<u8> = self
            .conn
            .lock()
            .map_err(|_| "store")?
            .query_row(
                "SELECT credential FROM gmail_push_grants_v1 WHERE revision=?",
                [rev],
                |r| r.get(0),
            )
            .map_err(|_| "grant")?;
        let data = self
            .crypto
            .decrypt_for(PURPOSE, rev, &enc)
            .map_err(|_| "crypto")?;
        String::from_utf8(data).map_err(|_| "crypto".into())
    }
    pub(crate) fn gmail_rotate(&self, rev: &str, refresh: &str) -> Result<(), String> {
        let blob = self
            .crypto
            .encrypt_for(PURPOSE, rev, refresh.as_bytes())
            .map_err(|_| "crypto")?;
        self.conn
            .lock()
            .map_err(|_| "store")?
            .execute(
                "UPDATE gmail_push_grants_v1 SET credential=? WHERE revision=?",
                params![blob, rev],
            )
            .map_err(|_| "store")?;
        Ok(())
    }
    pub(crate) fn gmail_hint(&self, email: &str, h: u64, now: i64) -> Result<(), String> {
        let conn = self.conn.lock().map_err(|_| "store")?;
        // Compare decimal length before lexical order: Gmail history IDs are u64, not signed SQLite integers.
        let n = h.to_string();
        conn.execute("UPDATE gmail_push_grants_v1 SET pending=?1,due=MIN(due,?2) WHERE email=?3 AND (length(cursor)<length(?1) OR (length(cursor)=length(?1) AND cursor<?1)) AND (length(pending)<length(?1) OR (length(pending)=length(?1) AND pending<?1))",
 params![n,now,email]).map_err(|_|"store")?;
        Ok(())
    }
    pub(crate) fn gmail_defer(&self, rev: &str, until: i64) {
        if let Ok(c) = self.conn.lock() {
            let _ = c.execute(
                "UPDATE gmail_push_grants_v1 SET due=? WHERE revision=?",
                params![until, rev],
            );
        }
    }
    pub(crate) fn gmail_renew(&self, rev: &str, expires: i64, now: i64) -> Result<(), String> {
        self.conn
            .lock()
            .map_err(|_| "store")?
            .execute(
                "UPDATE gmail_push_grants_v1 SET expires=?,renewed=? WHERE revision=?",
                params![expires, now, rev],
            )
            .map_err(|_| "store")?;
        Ok(())
    }
    pub(crate) fn gmail_advance(&self, g: &Grant, h: u64, now: i64) -> Result<(), String> {
        self.conn.lock().map_err(|_|"store")?.execute("UPDATE gmail_push_grants_v1 SET cursor=?1,due=CASE WHEN length(pending)>length(?1) OR (length(pending)=length(?1) AND pending>?1) THEN ?2+8 ELSE ?2+600 END WHERE revision=?3 AND cursor=?4",
 params![h.to_string(),now,g.revision,g.cursor]).map_err(|_|"store")?;
        Ok(())
    }
    pub(crate) fn gmail_revoke_revision(&self, r: &str) {
        if let Ok(c) = self.conn.lock() {
            let _ = c.execute("DELETE FROM gmail_push_grants_v1 WHERE revision=?", [r]);
        }
    }
    pub(crate) fn gmail_active(&self, rev: &str) -> bool {
        self.conn.lock().ok().is_some_and(|c| {
            c.query_row(
                "SELECT 1 FROM gmail_push_grants_v1 WHERE revision=?",
                [rev],
                |r| r.get::<_, i64>(0),
            )
            .is_ok()
        })
    }
    pub(crate) fn gmail_remove(&self, d: &str, a: &str) -> Result<(), String> {
        self.conn
            .lock()
            .map_err(|_| "store")?
            .execute(
                "DELETE FROM gmail_push_grants_v1 WHERE device=? AND account=?",
                [d, a],
            )
            .map_err(|_| "store")?;
        Ok(())
    }
}
