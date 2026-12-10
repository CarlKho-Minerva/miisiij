//! Consent-based client diagnostics: a device may upload a JSON report
//! (up to 256 KiB), list and delete its own uploads. Stored as opaque files
//! under `<data_dir>/diagnostics/<device_id>/`, kept 14 days. The server
//! checks only that the upload is JSON; it never reads or logs its content.

use super::{now_secs, random_bytes, read_body, ApiErr, ApiResult, AppState, Auth, KIB};
use axum::body::Body;
use axum::extract::State;
use axum::http::StatusCode;
use axum::Json;
use rusqlite::params;
use serde::Serialize;
use std::path::{Path, PathBuf};

pub const DIAG_TTL_SECS: u64 = 14 * 24 * 3600;
const DIAG_LIMIT: usize = 256 * KIB;
const MAX_PER_DEVICE: u64 = 20;

#[derive(Serialize)]
pub struct DiagnosticsUploaded {
    pub id: String,
    pub expires_at: u64,
}

#[derive(Serialize)]
pub struct DiagnosticsItem {
    pub id: String,
    pub size: u64,
    pub created_at: u64,
    pub expires_at: u64,
}

#[derive(Serialize)]
pub struct DiagnosticsList {
    pub items: Vec<DiagnosticsItem>,
}

pub fn device_dir(data_dir: &Path, device_id: &str) -> PathBuf {
    data_dir.join("diagnostics").join(device_id)
}

pub async fn remove_device_files(data_dir: &Path, device_id: &str) {
    let dir = device_dir(data_dir, device_id);
    if let Err(e) = tokio::fs::remove_dir_all(&dir).await {
        if e.kind() != std::io::ErrorKind::NotFound {
            tracing::warn!(error = %e, "could not remove a device's diagnostics directory");
        }
    }
}

pub async fn upload(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<DiagnosticsUploaded>> {
    let data = read_body(body, DIAG_LIMIT).await?;
    if serde_json::from_slice::<serde::de::IgnoredAny>(&data).is_err() {
        return Err(ApiErr::bad_request("diagnostics must be a JSON document"));
    }
    let id = hex::encode(random_bytes::<16>());
    let dir = device_dir(&state.config.data_dir, &auth.device_id);
    tokio::fs::create_dir_all(&dir).await?;
    let path = dir.join(format!("{id}.json"));
    let count_device = auth.device_id.clone();
    let count: u64 = state
        .db
        .call(move |c| c.query_row("SELECT COUNT(*) FROM diagnostics WHERE device_id = ?1", params![count_device], |r| r.get(0)))
        .await?;
    if count >= MAX_PER_DEVICE {
        return Err(ApiErr::forbidden(format!("at most {MAX_PER_DEVICE} diagnostics uploads are kept per device")));
    }
    tokio::fs::write(&path, &data).await?;
    let now = now_secs();
    let size = data.len() as u64;
    let row_id = id.clone();
    let inserted = state
        .db
        .call(move |c| {
            c.execute(
                "INSERT INTO diagnostics (id, device_id, size, created_at) VALUES (?1, ?2, ?3, ?4)",
                params![row_id, auth.device_id, size, now],
            )
        })
        .await;
    if let Err(e) = inserted {
        let _ = tokio::fs::remove_file(&path).await;
        return Err(e.into());
    }
    Ok(Json(DiagnosticsUploaded { id, expires_at: now + DIAG_TTL_SECS }))
}

pub async fn list(State(state): State<AppState>, auth: Auth) -> ApiResult<Json<DiagnosticsList>> {
    let items = state
        .db
        .call(move |c| -> rusqlite::Result<Vec<DiagnosticsItem>> {
            c.prepare("SELECT id, size, created_at FROM diagnostics WHERE device_id = ?1 ORDER BY created_at, id")?
                .query_map(params![auth.device_id], |r| {
                    let created_at: u64 = r.get(2)?;
                    Ok(DiagnosticsItem { id: r.get(0)?, size: r.get(1)?, created_at, expires_at: created_at + DIAG_TTL_SECS })
                })?
                .collect()
        })
        .await?;
    Ok(Json(DiagnosticsList { items }))
}

pub async fn delete_all(State(state): State<AppState>, auth: Auth) -> ApiResult<StatusCode> {
    let device = auth.device_id.clone();
    state.db.call(move |c| c.execute("DELETE FROM diagnostics WHERE device_id = ?1", params![device])).await?;
    remove_device_files(&state.config.data_dir, &auth.device_id).await;
    Ok(StatusCode::NO_CONTENT)
}
