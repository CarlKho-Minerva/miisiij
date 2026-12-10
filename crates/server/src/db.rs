//! SQLite storage: one connection, used from a blocking thread, with
//! versioned migrations applied at startup.
//!
//! WAL mode with `synchronous=FULL`, so an acknowledged write survives a
//! power cut. All database work goes through `Db::call`, which runs on the
//! blocking pool and holds the connection for the whole closure; that makes
//! every closure atomic with respect to the others.

use crate::metrics::Metrics;
use anyhow::Context;
use rusqlite::{Connection, OptionalExtension};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Instant;

/// Ordered schema steps. Never edit a step that has shipped; append a new one.
const MIGRATIONS: &[&str] = &[
    // 1: initial schema
    r#"
    CREATE TABLE users (
        user_id      TEXT PRIMARY KEY,
        username     TEXT NOT NULL UNIQUE,
        display_name TEXT NOT NULL,
        aik_pub      BLOB NOT NULL,
        created_at   INTEGER NOT NULL
    );
    CREATE TABLE devices (
        device_id  TEXT PRIMARY KEY,
        user_id    TEXT NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
        cert_json  TEXT NOT NULL,
        token_hash BLOB NOT NULL UNIQUE,
        next_seq   INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX devices_user ON devices(user_id);
    -- Every device id ever registered; never deleted, so an id is never reused.
    CREATE TABLE seen_device_ids (device_id TEXT PRIMARY KEY) WITHOUT ROWID;
    CREATE TABLE revocations (
        device_id TEXT PRIMARY KEY,
        user_id   TEXT NOT NULL REFERENCES users(user_id) ON DELETE CASCADE,
        json      TEXT NOT NULL
    );
    CREATE INDEX revocations_user ON revocations(user_id);
    CREATE TABLE invites (
        code_hash  BLOB PRIMARY KEY,
        inviter    TEXT REFERENCES users(user_id) ON DELETE CASCADE,
        max_uses   INTEGER NOT NULL,
        uses       INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
    );
    CREATE TABLE key_packages (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        device_id   TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        kp          BLOB NOT NULL,
        last_resort INTEGER NOT NULL
    );
    CREATE INDEX key_packages_device ON key_packages(device_id, last_resort, id);
    CREATE UNIQUE INDEX key_packages_one_last_resort ON key_packages(device_id) WHERE last_resort = 1;
    CREATE TABLE groups (
        group_id       TEXT PRIMARY KEY,
        epoch          INTEGER NOT NULL,
        creator_device TEXT NOT NULL,
        created_at     INTEGER NOT NULL
    );
    CREATE TABLE group_members (
        group_id  TEXT NOT NULL REFERENCES groups(group_id) ON DELETE CASCADE,
        device_id TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        PRIMARY KEY (group_id, device_id)
    ) WITHOUT ROWID;
    CREATE INDEX group_members_device ON group_members(device_id);
    CREATE TABLE mailbox (
        device_id     TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        seq           INTEGER NOT NULL,
        group_id      TEXT NOT NULL,
        sender_device TEXT NOT NULL,
        kind          TEXT NOT NULL,
        epoch         INTEGER NOT NULL,
        payload       BLOB NOT NULL,
        ts            INTEGER NOT NULL,
        PRIMARY KEY (device_id, seq)
    ) WITHOUT ROWID;
    CREATE INDEX mailbox_ts ON mailbox(ts);
    CREATE TABLE sent (
        sender_device TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        msg_id        TEXT NOT NULL,
        resp_ts       INTEGER NOT NULL,
        resp_epoch    INTEGER NOT NULL,
        created_at    INTEGER NOT NULL,
        PRIMARY KEY (sender_device, msg_id)
    ) WITHOUT ROWID;
    CREATE INDEX sent_created ON sent(created_at);
    CREATE TABLE links (
        link_id    TEXT PRIMARY KEY,
        device_id  TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        sealed     BLOB NOT NULL,
        created_at INTEGER NOT NULL
    );
    CREATE TABLE backups (
        user_id    TEXT PRIMARY KEY REFERENCES users(user_id) ON DELETE CASCADE,
        data       BLOB NOT NULL,
        updated_at INTEGER NOT NULL
    );
    CREATE TABLE blobs (
        blob_id    TEXT PRIMARY KEY,
        size       INTEGER NOT NULL,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX blobs_created ON blobs(created_at);
    CREATE TABLE push_tokens (
        device_id       TEXT PRIMARY KEY REFERENCES devices(device_id) ON DELETE CASCADE,
        platform        TEXT NOT NULL,
        environment     TEXT,
        apns_token      TEXT,
        apns_voip_token TEXT,
        fcm_token       TEXT,
        bundle_id       TEXT,
        updated_at      INTEGER NOT NULL
    );
    CREATE TABLE diagnostics (
        id         TEXT PRIMARY KEY,
        device_id  TEXT NOT NULL REFERENCES devices(device_id) ON DELETE CASCADE,
        size       INTEGER NOT NULL,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX diagnostics_device ON diagnostics(device_id);
    "#,
    // 2: open sign-up and the per-account attachment allowance.
    // Which account uploaded each blob, so one account cannot fill the
    // shared total. Rows from before this step stay NULL and count for
    // nobody; deleting the account sets it back to NULL, which releases
    // its allowance while the blob stays readable until it expires.
    // The daily open sign-up counter holds a keyed hash of the address,
    // never the address itself (see signup.rs).
    r#"
    ALTER TABLE blobs ADD COLUMN uploader TEXT REFERENCES users(user_id) ON DELETE SET NULL;
    CREATE INDEX blobs_uploader ON blobs(uploader);
    CREATE TABLE signup_counts (
        day       INTEGER NOT NULL,
        addr_hash BLOB NOT NULL,
        count     INTEGER NOT NULL,
        PRIMARY KEY (day, addr_hash)
    ) WITHOUT ROWID;
    "#,
    // 3: the opt-in message archive. One per account. The encrypted file is
    // on disk under `<data_dir>/archives/<user_id>/<version>`; this row says
    // which file is current. Never expired; removed with the account.
    r#"
    CREATE TABLE archives (
        user_id    TEXT PRIMARY KEY REFERENCES users(user_id) ON DELETE CASCADE,
        version    TEXT NOT NULL,
        size       INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
    );
    "#,
];

pub fn db_path(data_dir: &Path) -> PathBuf {
    data_dir.join("miisiij.db")
}

/// Opens (creating if needed) the database in `data_dir` and brings the
/// schema up to date.
pub fn open(data_dir: &Path) -> anyhow::Result<Connection> {
    open_at_version(data_dir, MIGRATIONS.len())
}

/// Like `open`, but stops at schema `version`. Upgrade tests use it to build
/// a database exactly as an earlier release left it.
#[doc(hidden)]
pub fn open_at_version(data_dir: &Path, version: usize) -> anyhow::Result<Connection> {
    std::fs::create_dir_all(data_dir).with_context(|| format!("creating data dir {}", data_dir.display()))?;
    let mut conn = Connection::open(db_path(data_dir)).context("opening database")?;
    conn.busy_timeout(std::time::Duration::from_secs(10))?;
    let mode: String = conn.query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))?;
    anyhow::ensure!(mode.eq_ignore_ascii_case("wal"), "database refused WAL mode ({mode})");
    // fullfsync matters on macOS only, where plain fsync leaves data in the
    // drive cache; elsewhere SQLite ignores it.
    conn.execute_batch("PRAGMA synchronous=FULL; PRAGMA fullfsync=ON; PRAGMA checkpoint_fullfsync=ON; PRAGMA foreign_keys=ON;")?;
    migrate(&mut conn, version)?;
    Ok(conn)
}

pub fn schema_version(conn: &Connection) -> rusqlite::Result<u32> {
    conn.query_row("SELECT version FROM schema_version", [], |r| r.get(0)).optional().map(|v| v.unwrap_or(0))
}

fn migrate(conn: &mut Connection, target: usize) -> anyhow::Result<()> {
    conn.execute_batch("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)")?;
    let current = schema_version(conn)? as usize;
    anyhow::ensure!(
        current <= MIGRATIONS.len(),
        "database schema version {current} is newer than this server ({})",
        MIGRATIONS.len()
    );
    for (i, step) in MIGRATIONS.iter().enumerate().take(target).skip(current) {
        let tx = conn.transaction()?;
        tx.execute_batch(step).with_context(|| format!("migration {}", i + 1))?;
        tx.execute("DELETE FROM schema_version", [])?;
        tx.execute("INSERT INTO schema_version (version) VALUES (?1)", [(i + 1) as u32])?;
        tx.commit()?;
    }
    Ok(())
}

/// Shared handle to the connection.
#[derive(Clone)]
pub struct Db {
    conn: Arc<Mutex<Connection>>,
    metrics: Arc<Metrics>,
}

impl Db {
    pub fn new(conn: Connection, metrics: Arc<Metrics>) -> Self {
        Db { conn: Arc::new(Mutex::new(conn)), metrics }
    }

    /// Runs `f` with exclusive use of the connection on the blocking pool.
    pub async fn call<R, F>(&self, f: F) -> R
    where
        F: FnOnce(&mut Connection) -> R + Send + 'static,
        R: Send + 'static,
    {
        let conn = self.conn.clone();
        let metrics = self.metrics.clone();
        let started = Instant::now();
        let out = tokio::task::spawn_blocking(move || {
            let mut c = conn.lock().unwrap_or_else(|e| e.into_inner());
            f(&mut c)
        })
        .await;
        metrics.db.observe(started.elapsed());
        match out {
            Ok(r) => r,
            Err(e) => std::panic::resume_unwind(e.into_panic()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn migrations_apply_once_and_settings_hold() {
        let dir = tempfile::tempdir().unwrap();
        let c = open(dir.path()).unwrap();
        assert_eq!(schema_version(&c).unwrap() as usize, MIGRATIONS.len());
        let sync: i64 = c.query_row("PRAGMA synchronous", [], |r| r.get(0)).unwrap();
        assert_eq!(sync, 2, "synchronous=FULL");
        let fk: i64 = c.query_row("PRAGMA foreign_keys", [], |r| r.get(0)).unwrap();
        assert_eq!(fk, 1);
        drop(c);
        let c = open(dir.path()).unwrap();
        assert_eq!(schema_version(&c).unwrap() as usize, MIGRATIONS.len());
    }
}
