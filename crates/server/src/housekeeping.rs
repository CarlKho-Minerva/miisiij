//! Periodic expiry: mailbox items and blobs after 30 days, idempotency
//! records after 7 days, link blobs after 10 minutes, used-up and expired
//! invitations, diagnostics after 14 days, groups nobody is in, open
//! sign-up counter rows older than two days. Message archives never expire;
//! only archive files that no row points at are removed.

use crate::metrics::HousekeepingReport;
use crate::routes::{archive, blobs, diagnostics, now_ms, now_secs, AppState};
use rusqlite::{params, Connection};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const MAILBOX_TTL_MS: u64 = 30 * 24 * 3600 * 1000;
const IDEMPOTENCY_TTL_SECS: u64 = 7 * 24 * 3600;
const LINK_TTL_SECS: u64 = 600;
const TMP_UPLOAD_TTL: Duration = Duration::from_secs(3600);

/// Database part of a pass. Returns the report and the files to remove.
pub fn expire_rows(c: &mut Connection, now_s: u64, now_ms: u64, data_dir: &Path) -> rusqlite::Result<(HousekeepingReport, Vec<PathBuf>)> {
    let tx = c.transaction()?;
    let mut r = HousekeepingReport { at_unix: now_s, ..Default::default() };
    let mut files = Vec::new();
    r.mailbox_items = tx.execute("DELETE FROM mailbox WHERE ts < ?1", params![now_ms.saturating_sub(MAILBOX_TTL_MS)])? as u64;
    r.idempotency_records =
        tx.execute("DELETE FROM sent WHERE created_at < ?1", params![now_s.saturating_sub(IDEMPOTENCY_TTL_SECS)])? as u64;
    r.link_blobs = tx.execute("DELETE FROM links WHERE created_at <= ?1", params![now_s.saturating_sub(LINK_TTL_SECS)])? as u64;
    r.invites = tx.execute("DELETE FROM invites WHERE uses >= max_uses OR expires_at <= ?1", params![now_s])? as u64;
    // Today's and yesterday's rows stay; anything older goes.
    let today = crate::signup::day_of(now_s);
    r.signup_counts = tx.execute("DELETE FROM signup_counts WHERE day < ?1", params![today.saturating_sub(1)])? as u64;
    {
        let cutoff = now_s.saturating_sub(blobs::BLOB_TTL_SECS);
        let mut st = tx.prepare("DELETE FROM blobs WHERE created_at <= ?1 RETURNING blob_id")?;
        let ids: Vec<String> = st.query_map(params![cutoff], |row| row.get(0))?.collect::<Result<_, _>>()?;
        r.blobs = ids.len() as u64;
        files.extend(ids.iter().map(|id| blobs::blob_path(data_dir, id)));
    }
    {
        let cutoff = now_s.saturating_sub(diagnostics::DIAG_TTL_SECS);
        let mut st = tx.prepare("DELETE FROM diagnostics WHERE created_at <= ?1 RETURNING id, device_id")?;
        let rows: Vec<(String, String)> =
            st.query_map(params![cutoff], |row| Ok((row.get(0)?, row.get(1)?)))?.collect::<Result<_, _>>()?;
        r.diagnostics = rows.len() as u64;
        files.extend(rows.iter().map(|(id, dev)| diagnostics::device_dir(data_dir, dev).join(format!("{id}.json"))));
    }
    r.empty_groups =
        tx.execute("DELETE FROM groups WHERE NOT EXISTS (SELECT 1 FROM group_members m WHERE m.group_id = groups.group_id)", [])?
            as u64;
    tx.commit()?;
    Ok((r, files))
}

/// Removes leftovers of uploads that never finished.
async fn sweep_tmp(data_dir: &Path) {
    let Ok(mut rd) = tokio::fs::read_dir(blobs::tmp_dir(data_dir)).await else { return };
    while let Ok(Some(e)) = rd.next_entry().await {
        let old = e
            .metadata()
            .await
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| t.elapsed().ok())
            .is_some_and(|age| age > TMP_UPLOAD_TTL);
        if old {
            let _ = tokio::fs::remove_file(e.path()).await;
        }
    }
}

pub async fn run_once(state: &AppState) -> HousekeepingReport {
    let started = Instant::now();
    let data_dir = state.config.data_dir.clone();
    let dd = data_dir.clone();
    let (now_s, now_m) = (now_secs(), now_ms());
    let out = state.db.call(move |c| expire_rows(c, now_s, now_m, &dd)).await;
    let mut report = match out {
        Ok((r, files)) => {
            for f in files {
                if let Err(e) = tokio::fs::remove_file(&f).await {
                    if e.kind() != std::io::ErrorKind::NotFound {
                        tracing::warn!(error = %e, "housekeeping: could not remove an expired file");
                    }
                }
            }
            r
        }
        Err(e) => {
            tracing::error!(error = %e, "housekeeping failed");
            HousekeepingReport { at_unix: now_s, error: Some(e.to_string()), ..Default::default() }
        }
    };
    sweep_tmp(&data_dir).await;
    match state.db.call(|c| archive::known(c)).await {
        Ok(known) => {
            let dd = data_dir.clone();
            report.archive_orphans =
                tokio::task::spawn_blocking(move || archive::sweep(&dd, &known, TMP_UPLOAD_TTL)).await.unwrap_or(0);
        }
        Err(e) => tracing::error!(error = %e, "housekeeping: could not list archives"),
    }
    state.limiter.prune();
    report.duration = started.elapsed();
    tracing::info!(
        target: "miisiij::housekeeping",
        mailbox_items = report.mailbox_items,
        blobs = report.blobs,
        idempotency_records = report.idempotency_records,
        link_blobs = report.link_blobs,
        invites = report.invites,
        diagnostics = report.diagnostics,
        empty_groups = report.empty_groups,
        signup_counts = report.signup_counts,
        archive_orphans = report.archive_orphans,
        ok = report.error.is_none(),
        "housekeeping"
    );
    *state.metrics.housekeeping.lock().unwrap_or_else(|e| e.into_inner()) = Some(report.clone());
    report
}

pub fn spawn(state: AppState) {
    tokio::spawn(async move {
        let every = state.config.housekeeping_every;
        let mut tick = tokio::time::interval(every);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                _ = tick.tick() => { run_once(&state).await; }
                _ = state.shutdown.cancelled() => return,
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expires_old_rows_only() {
        let dir = tempfile::tempdir().unwrap();
        let mut c = crate::db::open(dir.path()).unwrap();
        let now = 10_000_000u64;
        c.execute_batch(&format!(
            "INSERT INTO users VALUES ('u1','alice','',x'00',0);
             INSERT INTO devices VALUES ('d1','u1','{{}}',x'01',3,0);
             INSERT INTO mailbox VALUES ('d1',1,'g','s','app',0,x'00',{old_ms});
             INSERT INTO mailbox VALUES ('d1',2,'g','s','app',0,x'00',{new_ms});
             INSERT INTO sent VALUES ('d1','m1',0,0,{old_sent});
             INSERT INTO sent VALUES ('d1','m2',0,0,{now});
             INSERT INTO invites VALUES (x'aa',NULL,1,1,0,{future});
             INSERT INTO invites VALUES (x'bb',NULL,1,0,0,{past});
             INSERT INTO invites VALUES (x'cc',NULL,2,1,0,{future});
             INSERT INTO links VALUES ('l1','d1',x'00',{old_link});
             INSERT INTO links VALUES ('l2','d1',x'00',{now});
             INSERT INTO blobs (blob_id, size, created_at) VALUES ('b1',5,{old_blob});
             INSERT INTO blobs (blob_id, size, created_at) VALUES ('b2',5,{now});
             INSERT INTO signup_counts VALUES ({day} - 2, x'01', 1);
             INSERT INTO signup_counts VALUES ({day} - 1, x'02', 1);
             INSERT INTO signup_counts VALUES ({day}, x'03', 1);
             INSERT INTO groups VALUES ('g1',0,'d1',0);
             INSERT INTO groups VALUES ('g2',0,'d1',0);
             INSERT INTO group_members VALUES ('g2','d1');",
            old_ms = now * 1000 - MAILBOX_TTL_MS - 1,
            new_ms = now * 1000,
            old_sent = now - IDEMPOTENCY_TTL_SECS - 1,
            future = now + 100,
            past = now - 1,
            old_link = now - 601,
            old_blob = now - blobs::BLOB_TTL_SECS - 1,
            day = crate::signup::day_of(now),
        ))
        .unwrap();
        let (r, files) = expire_rows(&mut c, now, now * 1000, dir.path()).unwrap();
        assert_eq!(
            (r.mailbox_items, r.idempotency_records, r.invites, r.link_blobs, r.blobs, r.empty_groups),
            (1, 1, 2, 1, 1, 1)
        );
        assert_eq!(files, vec![blobs::blob_path(dir.path(), "b1")]);
        assert_eq!(r.signup_counts, 1, "only the row from two days ago goes");
        let left: i64 = c.query_row("SELECT COUNT(*) FROM mailbox", [], |r| r.get(0)).unwrap();
        assert_eq!(left, 1);
    }
}
