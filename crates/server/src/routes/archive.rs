//! The opt-in message archive: one encrypted file per account, written by
//! the person's devices and read back only by a current device of the same
//! account. The server never holds the key; to it the file is opaque bytes.
//!
//! Files live under `<data_dir>/archives/<user_id>/<version>`, where
//! `version` is 32 random hex characters chosen per upload. The `archives`
//! row names the current version. An upload is written to a temporary file,
//! synced, moved into place, and only then made current in one transaction,
//! so a reader always gets a complete file and a crash never leaves a
//! half-written archive behind the row. Housekeeping never expires it; it
//! removes only files no row points at (see `sweep`).

use super::{blobs, now_secs, random_bytes, ApiErr, ApiResult, AppState, Auth};
use axum::body::{Body, HttpBody};
use axum::extract::{Query, State};
use axum::http::{header, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use super::accounts::is_user_id;
use miisiij_proto::identity::is_hex_id;
use miisiij_proto::{ArchiveInfo, ArchivePutResp};
use rusqlite::{params, OptionalExtension, TransactionBehavior};
use serde::Deserialize;
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub fn archive_root(data_dir: &Path) -> PathBuf {
    data_dir.join("archives")
}

pub fn tmp_dir(data_dir: &Path) -> PathBuf {
    archive_root(data_dir).join("tmp")
}

pub fn user_dir(data_dir: &Path, user_id: &str) -> PathBuf {
    archive_root(data_dir).join(user_id)
}

pub fn archive_path(data_dir: &Path, user_id: &str, version: &str) -> PathBuf {
    user_dir(data_dir, user_id).join(version)
}

fn current(c: &rusqlite::Connection, user_id: &str) -> rusqlite::Result<Option<(String, u64, u64)>> {
    c.query_row("SELECT version, size, updated_at FROM archives WHERE user_id = ?1", params![user_id], |r| {
        Ok((r.get(0)?, r.get(1)?, r.get(2)?))
    })
    .optional()
}

async fn remove_quietly(path: &Path) {
    if let Err(e) = tokio::fs::remove_file(path).await {
        if e.kind() != std::io::ErrorKind::NotFound {
            tracing::warn!(error = %e, "archive: could not remove a replaced file");
        }
    }
}

/// `PUT /v1/archive`: replaces the caller's account archive.
pub async fn put(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<ArchivePutResp>> {
    let max = state.config.archive_max_bytes;
    if max == 0 {
        return Err(ApiErr::forbidden("This server does not keep message backups."));
    }
    if body.size_hint().lower() > max {
        return Err(ApiErr::too_large());
    }
    let data_dir = state.config.data_dir.clone();
    let tmp_root = tmp_dir(&data_dir);
    tokio::fs::create_dir_all(&tmp_root).await?;
    let tmp = tmp_root.join(hex::encode(random_bytes::<16>()));
    let size = match blobs::write_body(&tmp, body, max).await {
        Ok(n) if n > 0 => n,
        Ok(_) => {
            remove_quietly(&tmp).await;
            return Err(ApiErr::bad_request("empty archive"));
        }
        Err(e) => {
            remove_quietly(&tmp).await;
            return Err(e);
        }
    };
    let version = hex::encode(random_bytes::<16>());
    let dest = archive_path(&data_dir, &auth.user_id, &version);
    if let Err(e) = async {
        tokio::fs::create_dir_all(user_dir(&data_dir, &auth.user_id)).await?;
        tokio::fs::rename(&tmp, &dest).await
    }
    .await
    {
        remove_quietly(&tmp).await;
        return Err(e.into());
    }
    let now = now_secs();
    let (uid, v) = (auth.user_id.clone(), version.clone());
    let replaced = state
        .db
        .call(move |c| -> rusqlite::Result<Option<String>> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let old = current(&tx, &uid)?.map(|(v, _, _)| v);
            tx.execute(
                "INSERT INTO archives (user_id, version, size, updated_at) VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(user_id) DO UPDATE SET version = excluded.version, size = excluded.size, updated_at = excluded.updated_at",
                params![uid, v, size, now],
            )?;
            tx.commit()?;
            Ok(old)
        })
        .await;
    match replaced {
        Ok(old) => {
            if let Some(old) = old.filter(|o| is_hex_id(o)) {
                remove_quietly(&archive_path(&data_dir, &auth.user_id, &old)).await;
            }
            Ok(Json(ArchivePutResp { version, size, updated_at: now }))
        }
        Err(e) => {
            // For example the account was deleted while the upload ran.
            remove_quietly(&dest).await;
            Err(e.into())
        }
    }
}

/// `GET /v1/archive`: the caller's account archive, or 404.
pub async fn get(State(state): State<AppState>, auth: Auth) -> ApiResult<Response> {
    let uid = auth.user_id.clone();
    let row = state.db.call(move |c| current(c, &uid)).await?;
    let Some((version, _, _)) = row else { return Err(ApiErr::not_found()) };
    if !is_hex_id(&version) {
        return Err(ApiErr::not_found());
    }
    let file = match tokio::fs::File::open(archive_path(&state.config.data_dir, &auth.user_id, &version)).await {
        Ok(f) => f,
        // Replaced between the lookup and the open: the person can retry.
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(ApiErr::not_found()),
        Err(e) => return Err(e.into()),
    };
    // The length of the file actually opened, so a replacement that lands
    // in between cannot make the header disagree with the body.
    let len = file.metadata().await?.len();
    let body = Body::from_stream(tokio_util::io::ReaderStream::new(file));
    Ok((
        [
            (header::CONTENT_TYPE, "application/octet-stream".to_string()),
            (header::CONTENT_LENGTH, len.to_string()),
            (header::CACHE_CONTROL, "no-store".to_string()),
        ],
        body,
    )
        .into_response())
}

/// `GET /v1/archive/info`: what is stored for the caller's account.
/// A row whose file is missing (a server restored from an incomplete copy)
/// reads as no archive, so devices upload again.
pub async fn info(State(state): State<AppState>, auth: Auth) -> ApiResult<Json<ArchiveInfo>> {
    let uid = auth.user_id.clone();
    let mut info = state
        .db
        .call(move |c| -> rusqlite::Result<ArchiveInfo> {
            let recovery = c.query_row("SELECT 1 FROM backups WHERE user_id = ?1", params![uid], |_| Ok(())).optional()?.is_some();
            Ok(match current(c, &uid)? {
                Some((version, size, updated_at)) => ArchiveInfo { exists: true, version: Some(version), size, updated_at, recovery },
                None => ArchiveInfo { recovery, ..Default::default() },
            })
        })
        .await?;
    if let Some(v) = info.version.as_deref() {
        let present = is_hex_id(v) && tokio::fs::try_exists(archive_path(&state.config.data_dir, &auth.user_id, v)).await.unwrap_or(false);
        if !present {
            info = ArchiveInfo { recovery: info.recovery, ..Default::default() };
        }
    }
    Ok(Json(info))
}

#[derive(Deserialize)]
pub struct DeleteQuery {
    version: Option<String>,
}

/// `DELETE /v1/archive[?version=]`: removes the caller's account archive.
/// With `version`, only if that is still the current copy, so a device can
/// take back its own upload without removing a newer one. Always 204.
pub async fn delete(State(state): State<AppState>, auth: Auth, Query(q): Query<DeleteQuery>) -> ApiResult<StatusCode> {
    if q.version.as_deref().is_some_and(|v| !is_hex_id(v)) {
        return Err(ApiErr::bad_request("version must be 32 lowercase hex characters"));
    }
    let uid = auth.user_id.clone();
    let removed = state
        .db
        .call(move |c| -> rusqlite::Result<Option<String>> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let Some((v, _, _)) = current(&tx, &uid)? else { return Ok(None) };
            if q.version.as_deref().is_some_and(|want| want != v) {
                return Ok(None);
            }
            tx.execute("DELETE FROM archives WHERE user_id = ?1", params![uid])?;
            tx.commit()?;
            Ok(Some(v))
        })
        .await?;
    if let Some(v) = removed.filter(|v| is_hex_id(v)) {
        remove_quietly(&archive_path(&state.config.data_dir, &auth.user_id, &v)).await;
    }
    Ok(StatusCode::NO_CONTENT)
}

/// After an account is deleted (its row is gone by cascade): removes its
/// folder. `user_id` comes from the authenticated device, never from input.
pub async fn remove_account(data_dir: &Path, user_id: &str) {
    if !is_user_id(user_id) {
        return;
    }
    if let Err(e) = tokio::fs::remove_dir_all(user_dir(data_dir, user_id)).await {
        if e.kind() != std::io::ErrorKind::NotFound {
            tracing::warn!(error = %e, "archive: could not remove a deleted account's folder");
        }
    }
}

/// Every `(user_id, version)` a row points at.
pub fn known(c: &rusqlite::Connection) -> rusqlite::Result<HashSet<(String, String)>> {
    c.prepare("SELECT user_id, version FROM archives")?.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect()
}

fn older_than(meta: &std::fs::Metadata, min_age: Duration) -> bool {
    meta.modified().ok().and_then(|t| t.elapsed().ok()).is_some_and(|age| age >= min_age)
}

/// Removes files no row points at (a crash between moving an upload into
/// place and recording it, or between replacing and removing the old copy)
/// and unfinished uploads, once they are older than `min_age`, so an upload
/// still in flight is never touched. Never removes a current archive.
/// Returns how many files it removed.
pub fn sweep(data_dir: &Path, known: &HashSet<(String, String)>, min_age: Duration) -> u64 {
    let mut removed = 0;
    let Ok(users) = std::fs::read_dir(archive_root(data_dir)) else { return 0 };
    for entry in users.flatten() {
        let dir = entry.path();
        let Some(name) = dir.file_name().and_then(|n| n.to_str()).map(str::to_string) else { continue };
        let Ok(files) = std::fs::read_dir(&dir) else { continue };
        let is_tmp = name == "tmp";
        for f in files.flatten() {
            let version = f.file_name().to_string_lossy().into_owned();
            if !is_tmp && known.contains(&(name.clone(), version)) {
                continue;
            }
            let old = f.metadata().is_ok_and(|m| m.is_file() && older_than(&m, min_age));
            if old && std::fs::remove_file(f.path()).is_ok() {
                removed += 1;
            }
        }
        if !is_tmp {
            // Succeeds only when the folder is empty.
            let _ = std::fs::remove_dir(&dir);
        }
    }
    removed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sweep_removes_only_unreferenced_files() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let (u1, u2) = ("uaaaaaaaaaaaaaaaaaaaaaaaaa", "ubbbbbbbbbbbbbbbbbbbbbbbbb");
        let (live, stale) = ("0".repeat(32), "1".repeat(32));
        for (u, v) in [(u1, &live), (u1, &stale), (u2, &stale)] {
            std::fs::create_dir_all(user_dir(d, u)).unwrap();
            std::fs::write(archive_path(d, u, v), b"x").unwrap();
        }
        std::fs::create_dir_all(tmp_dir(d)).unwrap();
        std::fs::write(tmp_dir(d).join("upload"), b"x").unwrap();
        let known: HashSet<(String, String)> = [(u1.to_string(), live.clone())].into();

        // Too young: nothing goes.
        assert_eq!(sweep(d, &known, Duration::from_secs(3600)), 0);
        assert!(archive_path(d, u1, &stale).exists());

        assert_eq!(sweep(d, &known, Duration::ZERO), 3);
        assert!(archive_path(d, u1, &live).exists(), "the current archive stays");
        assert!(!archive_path(d, u1, &stale).exists());
        assert!(!user_dir(d, u2).exists(), "an emptied folder goes too");
        assert!(tmp_dir(d).exists());
    }
}
