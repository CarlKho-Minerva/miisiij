//! Encrypted attachments, stored as files under `<data_dir>/blobs`, streamed
//! in both directions, kept 30 days.

use super::{now_secs, random_bytes, ApiErr, ApiResult, AppState, Auth};
use axum::body::{Body, HttpBody};
use axum::extract::{Path, State};
use axum::http::header;
use axum::response::{IntoResponse, Response};
use axum::Json;
use futures_util::StreamExt;
use miisiij_proto::identity::is_hex_id;
use miisiij_proto::BlobResp;
use rusqlite::{params, OptionalExtension};
use std::path::{Path as FsPath, PathBuf};
use tokio::io::AsyncWriteExt;

pub const BLOB_TTL_SECS: u64 = 30 * 24 * 3600;

pub fn blob_dir(data_dir: &FsPath) -> PathBuf {
    data_dir.join("blobs")
}

pub fn tmp_dir(data_dir: &FsPath) -> PathBuf {
    blob_dir(data_dir).join("tmp")
}

/// `<data_dir>/blobs/<first two hex chars>/<blob_id>`
pub fn blob_path(data_dir: &FsPath, blob_id: &str) -> PathBuf {
    blob_dir(data_dir).join(&blob_id[..2]).join(blob_id)
}

/// Bytes stored in total and by one account (blobs from before uploads
/// were recorded count for nobody).
fn stored_bytes(c: &rusqlite::Connection, user_id: &str) -> rusqlite::Result<(u64, u64)> {
    let total: i64 = c.query_row("SELECT COALESCE(SUM(size), 0) FROM blobs", [], |r| r.get(0))?;
    let mine: i64 =
        c.query_row("SELECT COALESCE(SUM(size), 0) FROM blobs WHERE uploader = ?1", params![user_id], |r| r.get(0))?;
    Ok((total.max(0) as u64, mine.max(0) as u64))
}

/// The person's own allowance first (it is the one they can act on), then
/// the server's total.
fn check_quota(total: u64, mine: u64, size: u64, quota: u64, per_user: u64) -> ApiResult<()> {
    if per_user > 0 && mine + size > per_user {
        return Err(ApiErr::account_storage_full());
    }
    if total + size > quota {
        return Err(ApiErr::storage_full());
    }
    Ok(())
}

pub async fn upload(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<BlobResp>> {
    let max = state.config.max_blob_bytes;
    if body.size_hint().lower() > max {
        return Err(ApiErr::too_large());
    }
    // Refuse early when a quota is already reached, and again, atomically
    // with the insert, once the upload's real size is known.
    let quota = state.config.blob_quota_bytes;
    let per_user = state.config.blob_quota_per_user_bytes;
    let uid = auth.user_id.clone();
    let (total, mine) = state.db.call(move |c| stored_bytes(c, &uid)).await?;
    check_quota(total, mine, body.size_hint().lower().max(1), quota, per_user)?;
    let data_dir = state.config.data_dir.clone();
    let tmp_root = tmp_dir(&data_dir);
    tokio::fs::create_dir_all(&tmp_root).await?;
    let tmp = tmp_root.join(hex::encode(random_bytes::<16>()));
    let result = write_body(&tmp, body, max).await;
    let size = match result {
        Ok(n) if n > 0 => n,
        Ok(_) => {
            let _ = tokio::fs::remove_file(&tmp).await;
            return Err(ApiErr::bad_request("empty blob"));
        }
        Err(e) => {
            let _ = tokio::fs::remove_file(&tmp).await;
            return Err(e);
        }
    };
    let blob_id = hex::encode(random_bytes::<16>());
    let dest = blob_path(&data_dir, &blob_id);
    if let Some(parent) = dest.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }
    tokio::fs::rename(&tmp, &dest).await?;
    let created = now_secs();
    let id = blob_id.clone();
    let uploader = auth.user_id;
    // One closure holds the connection, so the check and the insert cannot
    // interleave with another upload's.
    let inserted = state
        .db
        .call(move |c| -> ApiResult<()> {
            let (total, mine) = stored_bytes(c, &uploader)?;
            check_quota(total, mine, size, quota, per_user)?;
            c.execute(
                "INSERT INTO blobs (blob_id, size, created_at, uploader) VALUES (?1, ?2, ?3, ?4)",
                params![id, size, created, uploader],
            )?;
            Ok(())
        })
        .await;
    if let Err(e) = inserted {
        let _ = tokio::fs::remove_file(&dest).await;
        return Err(e);
    }
    Ok(Json(BlobResp { blob_id, expires_at: created + BLOB_TTL_SECS }))
}

/// Streams the body to `path`, fsyncs it, and returns its size.
pub(crate) async fn write_body(path: &FsPath, body: Body, max: u64) -> ApiResult<u64> {
    let mut file = tokio::fs::File::create(path).await?;
    let mut stream = body.into_data_stream();
    let mut size: u64 = 0;
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| ApiErr::bad_request("could not read the request body"))?;
        size += chunk.len() as u64;
        if size > max {
            return Err(ApiErr::too_large());
        }
        file.write_all(&chunk).await?;
    }
    file.sync_all().await?;
    Ok(size)
}

pub async fn download(State(state): State<AppState>, _auth: Auth, Path(blob_id): Path<String>) -> ApiResult<Response> {
    if !is_hex_id(&blob_id) {
        return Err(ApiErr::not_found());
    }
    let id = blob_id.clone();
    let row: Option<(u64, u64)> = state
        .db
        .call(move |c| {
            c.query_row("SELECT size, created_at FROM blobs WHERE blob_id = ?1", params![id], |r| Ok((r.get(0)?, r.get(1)?)))
                .optional()
        })
        .await?;
    let Some((size, created)) = row else { return Err(ApiErr::not_found()) };
    if created + BLOB_TTL_SECS <= now_secs() {
        return Err(ApiErr::not_found());
    }
    let file = match tokio::fs::File::open(blob_path(&state.config.data_dir, &blob_id)).await {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(ApiErr::not_found()),
        Err(e) => return Err(e.into()),
    };
    let body = Body::from_stream(tokio_util::io::ReaderStream::new(file));
    Ok((
        [
            (header::CONTENT_TYPE, "application/octet-stream".to_string()),
            (header::CONTENT_LENGTH, size.to_string()),
            (header::CACHE_CONTROL, "private, max-age=86400, immutable".to_string()),
        ],
        body,
    )
        .into_response())
}
