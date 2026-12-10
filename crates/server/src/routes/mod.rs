//! HTTP routes, shared state, errors, authentication, body limits, rate
//! limiting and request logging.

pub mod accounts;
pub mod admin;
pub mod archive;
pub mod blobs;
pub mod calls;
pub mod delivery;
pub mod diagnostics;
pub mod limits;

use crate::config::Config;
use crate::db::Db;
use crate::metrics::Metrics;
use crate::push::PushQueue;
use crate::ws::{self, Hub};
use axum::body::{Body, HttpBody};
use axum::extract::{ConnectInfo, FromRequestParts, MatchedPath, Request, State};
use axum::http::{header, request::Parts, HeaderMap, HeaderName, HeaderValue, Method, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use futures_util::StreamExt;
use miisiij_proto::{codes, ApiError};
use rand::RngCore;
use serde::de::DeserializeOwned;
use sha2::{Digest, Sha256};
use std::net::{IpAddr, SocketAddr};
use std::ops::Deref;
use std::sync::Arc;
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tokio_util::sync::CancellationToken;
use tower::ServiceExt;

pub struct Inner {
    pub config: Config,
    pub db: Db,
    pub metrics: Arc<Metrics>,
    pub hub: Arc<Hub>,
    pub push: Option<PushQueue>,
    pub limiter: limits::Limiter,
    /// Keys the open sign-up counter's address hashes.
    pub signup_key: crate::signup::AddressKey,
    pub shutdown: CancellationToken,
    /// Serves the web client, when `MIISIIJ_WEB_DIR` is set.
    pub web: Option<Router>,
}

#[derive(Clone)]
pub struct AppState(pub Arc<Inner>);

impl Deref for AppState {
    type Target = Inner;
    fn deref(&self) -> &Inner {
        &self.0
    }
}

pub fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

pub fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0)
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    rand::rngs::OsRng.fill_bytes(&mut b);
    b
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct ApiErr {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
    pub current_epoch: Option<u64>,
    pub retry_after: Option<u64>,
}

impl ApiErr {
    pub fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        ApiErr { status, code, message: message.into(), current_epoch: None, retry_after: None }
    }
    pub fn bad_request(m: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, "bad_request", m)
    }
    pub fn unauthorized() -> Self {
        Self::new(StatusCode::UNAUTHORIZED, "unauthorized", "missing, unknown or revoked device token")
    }
    pub fn not_member() -> Self {
        Self::new(StatusCode::FORBIDDEN, "not_member", "this device is not a member of that group")
    }
    pub fn forbidden(m: impl Into<String>) -> Self {
        Self::new(StatusCode::FORBIDDEN, "forbidden", m)
    }
    pub fn not_found() -> Self {
        Self::new(StatusCode::NOT_FOUND, "not_found", "not found")
    }
    pub fn conflict(code: &'static str, m: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, m)
    }
    pub fn epoch_conflict(current: u64) -> Self {
        let mut e = Self::new(StatusCode::CONFLICT, "epoch_conflict", "stale epoch");
        e.current_epoch = Some(current);
        e
    }
    pub fn invite_invalid() -> Self {
        Self::new(StatusCode::GONE, "invite_invalid", "unknown, expired or used-up invitation")
    }
    pub fn storage_full() -> Self {
        Self::new(StatusCode::INSUFFICIENT_STORAGE, codes::STORAGE_FULL, "the server's attachment storage is full; try again later")
    }
    /// This account's own attachment allowance is used up.
    pub fn account_storage_full() -> Self {
        Self::new(
            StatusCode::INSUFFICIENT_STORAGE,
            codes::ACCOUNT_STORAGE_FULL,
            "Your attachment storage on this server is full. Attachments are removed 30 days after they are sent, which makes room again.",
        )
    }
    /// No invitation, and the server is not taking people without one.
    pub fn signup_closed() -> Self {
        Self::new(
            StatusCode::FORBIDDEN,
            codes::SIGNUP_CLOSED,
            "This server is not taking new families right now. Ask someone who uses it for an invitation.",
        )
    }
    /// No invitation, and the server could not tell where the request came
    /// from, so it cannot apply the daily limit. Same code as a shut door.
    pub fn signup_address_unknown() -> Self {
        Self::new(
            StatusCode::FORBIDDEN,
            codes::SIGNUP_CLOSED,
            "This server cannot take new families right now because it could not check where the request came from. Ask someone who uses it for an invitation.",
        )
    }
    /// No invitation, and the account cap for open sign-up is reached.
    pub fn signup_full() -> Self {
        Self::new(
            StatusCode::FORBIDDEN,
            codes::SIGNUP_FULL,
            "This server is full and is not taking new families. Ask someone who uses it for an invitation.",
        )
    }
    /// No invitation, and this address has used its allowance for the day.
    pub fn signup_limited(retry_after: u64) -> Self {
        let mut e = Self::new(
            StatusCode::TOO_MANY_REQUESTS,
            codes::SIGNUP_LIMITED,
            "Too many new accounts were made from this network today. Try again tomorrow, or ask someone who uses this server for an invitation.",
        );
        e.retry_after = Some(retry_after);
        e
    }
    pub fn too_large() -> Self {
        Self::new(StatusCode::PAYLOAD_TOO_LARGE, "too_large", "request body too large")
    }
    pub fn rate_limited(retry_after: u64) -> Self {
        let mut e = Self::new(StatusCode::TOO_MANY_REQUESTS, "rate_limited", "slow down");
        e.retry_after = Some(retry_after);
        e
    }
    pub fn internal() -> Self {
        Self::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "internal error")
    }
}

impl IntoResponse for ApiErr {
    fn into_response(self) -> Response {
        let body = ApiError { code: self.code.to_string(), message: self.message, current_epoch: self.current_epoch };
        let mut r = (self.status, Json(body)).into_response();
        if let Some(s) = self.retry_after {
            if let Ok(v) = HeaderValue::from_str(&s.to_string()) {
                r.headers_mut().insert(header::RETRY_AFTER, v);
            }
        }
        r
    }
}

impl From<rusqlite::Error> for ApiErr {
    fn from(e: rusqlite::Error) -> Self {
        // SQLite error text names tables and constraints, never bound values.
        tracing::error!(error = %e, "database error");
        ApiErr::internal()
    }
}

impl From<std::io::Error> for ApiErr {
    fn from(e: std::io::Error) -> Self {
        tracing::error!(error = %e, "io error");
        ApiErr::internal()
    }
}

pub type ApiResult<T> = Result<T, ApiErr>;

// ---------------------------------------------------------------------------
// Bodies
// ---------------------------------------------------------------------------

pub const KIB: usize = 1024;
pub const MIB: usize = 1024 * 1024;

/// Reads the whole body, refusing it with 413 past `limit` bytes.
pub async fn read_body(body: Body, limit: usize) -> ApiResult<Vec<u8>> {
    if body.size_hint().lower() > limit as u64 {
        return Err(ApiErr::too_large());
    }
    let mut stream = body.into_data_stream();
    let mut buf = Vec::new();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|_| ApiErr::bad_request("could not read the request body"))?;
        if buf.len() + chunk.len() > limit {
            return Err(ApiErr::too_large());
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

pub async fn read_json<T: DeserializeOwned>(body: Body, limit: usize) -> ApiResult<T> {
    let bytes = read_body(body, limit).await?;
    // serde's message describes the shape that failed, not the content.
    serde_json::from_slice(&bytes).map_err(|e| ApiErr::bad_request(format!("invalid JSON body: {}", e.classify_msg())))
}

trait ClassifyMsg {
    fn classify_msg(&self) -> &'static str;
}

impl ClassifyMsg for serde_json::Error {
    fn classify_msg(&self) -> &'static str {
        match self.classify() {
            serde_json::error::Category::Io => "io",
            serde_json::error::Category::Syntax => "syntax error",
            serde_json::error::Category::Data => "wrong field types or missing fields",
            serde_json::error::Category::Eof => "truncated",
        }
    }
}

// ---------------------------------------------------------------------------
// Authentication
// ---------------------------------------------------------------------------

/// An authenticated device.
#[derive(Clone, Debug)]
pub struct Auth {
    pub device_id: String,
    pub user_id: String,
}

pub fn bearer(headers: &HeaderMap) -> Option<String> {
    let v = headers.get(header::AUTHORIZATION)?.to_str().ok()?;
    let t = v.strip_prefix("Bearer ").or_else(|| v.strip_prefix("bearer "))?;
    Some(t.trim().to_string())
}

pub fn new_token() -> (String, [u8; 32]) {
    let raw = random_bytes::<32>();
    let token = miisiij_proto::b64::encode(&raw);
    let hash = sha256(token.as_bytes());
    (token, hash)
}

/// Looks the token up and applies the per-device rate limit.
pub async fn authenticate(state: &AppState, token: &str) -> ApiResult<Auth> {
    if token.is_empty() || token.len() > 128 {
        return Err(ApiErr::unauthorized());
    }
    let hash = sha256(token.as_bytes()).to_vec();
    let found = state
        .db
        .call(move |c| {
            use rusqlite::OptionalExtension;
            c.prepare_cached("SELECT device_id, user_id FROM devices WHERE token_hash = ?1")?
                .query_row([hash], |r| Ok(Auth { device_id: r.get(0)?, user_id: r.get(1)? }))
                .optional()
        })
        .await?;
    let auth = found.ok_or_else(ApiErr::unauthorized)?;
    if let Err(wait) = state.limiter.check_device(&auth.device_id) {
        state.metrics.rate_limited.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        return Err(ApiErr::rate_limited(wait));
    }
    Ok(auth)
}

impl FromRequestParts<AppState> for Auth {
    type Rejection = ApiErr;
    async fn from_request_parts(parts: &mut Parts, state: &AppState) -> Result<Self, ApiErr> {
        let token = bearer(&parts.headers).ok_or_else(ApiErr::unauthorized)?;
        authenticate(state, &token).await
    }
}

/// Every `X-Forwarded-For` header value, in the order received. A value
/// that is not text becomes an entry no address can be read from.
pub fn forwarded_for(headers: &HeaderMap) -> Vec<String> {
    headers.get_all("x-forwarded-for").iter().map(|v| v.to_str().unwrap_or("?").to_string()).collect()
}

/// The client address for limits that must not be skipped (see
/// client_addr.rs for the rule). `None` means the caller must refuse.
pub fn strict_client_ip(state: &AppState, headers: &HeaderMap, peer: Option<SocketAddr>) -> Option<IpAddr> {
    let xff = forwarded_for(headers);
    let refs: Vec<&str> = xff.iter().map(String::as_str).collect();
    crate::client_addr::derive(state.config.trust_proxy, &state.config.trusted_proxies, &refs, peer)
}

/// The key for the public rate limit: the client address, or, when it is
/// unknown, the TCP peer, so the limit still applies (shared by everyone
/// whose address is unknown).
pub fn client_ip(state: &AppState, headers: &HeaderMap, peer: Option<SocketAddr>) -> Option<IpAddr> {
    strict_client_ip(state, headers, peer).or_else(|| peer.map(|p| p.ip()))
}

async fn public_rate_limit(State(state): State<AppState>, req: Request, next: Next) -> Response {
    let peer = req.extensions().get::<ConnectInfo<SocketAddr>>().map(|c| c.0);
    if let Some(ip) = client_ip(&state, req.headers(), peer) {
        if let Err(wait) = state.limiter.check_ip(ip) {
            state.metrics.rate_limited.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            return ApiErr::rate_limited(wait).into_response();
        }
    }
    next.run(req).await
}

// ---------------------------------------------------------------------------
// Logging and metrics
// ---------------------------------------------------------------------------

/// One line per request: method, route template, status, latency. Never the
/// raw path, query, headers or body.
async fn observe(State(state): State<AppState>, req: Request, next: Next) -> Response {
    let started = Instant::now();
    let method = req.method().clone();
    let route = req
        .extensions()
        .get::<MatchedPath>()
        .map(|p| p.as_str().to_string())
        .unwrap_or_else(|| if req.uri().path().starts_with("/v1") { "(unmatched)".into() } else { "(static)".into() });
    let resp = next.run(req).await;
    let latency = started.elapsed();
    let status = resp.status().as_u16();
    state.metrics.record_request(method.as_str(), &route, status, latency);
    tracing::info!(
        target: "miisiij::http",
        method = %method,
        route = %route,
        status,
        latency_ms = (latency.as_secs_f64() * 1000.0 * 100.0).round() / 100.0,
        "request"
    );
    resp
}

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------

async fn healthz() -> &'static str {
    "ok"
}

async fn fallback(State(state): State<AppState>, req: Request) -> Response {
    let path = req.uri().path();
    if path == "/v1" || path.starts_with("/v1/") {
        return ApiErr::not_found().into_response();
    }
    match &state.web {
        Some(web) if matches!(*req.method(), Method::GET | Method::HEAD) => match web.clone().oneshot(req).await {
            Ok(r) => r,
            Err(never) => match never {},
        },
        _ => ApiErr::not_found().into_response(),
    }
}

pub fn web_router(dir: &std::path::Path) -> Router {
    use tower_http::services::{ServeDir, ServeFile};
    use tower_http::set_header::SetResponseHeaderLayer;
    let svc = ServeDir::new(dir).fallback(ServeFile::new(dir.join("index.html")));
    let headers: [(&str, &str); 5] = [
        (
            "content-security-policy",
            "default-src 'self'; connect-src 'self' wss: https:; img-src 'self' blob: data:; media-src 'self' blob:; worker-src 'self' blob:; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'",
        ),
        ("cross-origin-opener-policy", "same-origin"),
        ("cross-origin-embedder-policy", "require-corp"),
        ("x-content-type-options", "nosniff"),
        ("referrer-policy", "no-referrer"),
    ];
    let mut r = Router::new().fallback_service(svc);
    for (k, v) in headers {
        r = r.layer(SetResponseHeaderLayer::overriding(HeaderName::from_static(k), HeaderValue::from_static(v)));
    }
    r
}

pub fn router(state: AppState) -> Router {
    let public = Router::new()
        .route("/v1/info", get(accounts::info))
        .route("/v1/invites/{code}", get(accounts::invite_info))
        .route("/v1/register", post(accounts::register))
        .route("/v1/devices", post(accounts::add_device))
        .route("/v1/link/{link_id}", get(accounts::link_get))
        .route("/v1/backup/{user_id}", get(accounts::backup_get))
        .route_layer(middleware::from_fn_with_state(state.clone(), public_rate_limit));

    let authed = Router::new()
        .route("/v1/invites", post(accounts::create_invite))
        .route("/v1/users/lookup", get(accounts::user_lookup))
        .route("/v1/users/{user_id}", get(accounts::user_get))
        .route("/v1/profile", put(accounts::profile_put))
        .route("/v1/devices", get(accounts::devices_list))
        .route("/v1/devices/{device_id}", delete(accounts::device_revoke))
        .route("/v1/keypackages", post(accounts::kp_upload))
        .route("/v1/keypackages/count", get(accounts::kp_count))
        .route("/v1/keypackages/claim", post(accounts::kp_claim))
        .route("/v1/link/{link_id}", put(accounts::link_put))
        .route("/v1/backup", put(accounts::backup_put))
        .route("/v1/archive", put(archive::put).get(archive::get).delete(archive::delete))
        .route("/v1/archive/info", get(archive::info))
        .route("/v1/push", put(accounts::push_put))
        .route("/v1/account", delete(accounts::account_delete))
        .route("/v1/groups", post(delivery::create_group))
        .route("/v1/send", post(delivery::send))
        .route("/v1/mailbox", get(delivery::mailbox))
        .route("/v1/mailbox/ack", post(delivery::ack))
        .route("/v1/ws", get(ws::handler))
        .route("/v1/blobs", post(blobs::upload))
        .route("/v1/blobs/{blob_id}", get(blobs::download))
        .route("/v1/calls/join", post(calls::join))
        .route(
            "/v1/diagnostics",
            post(diagnostics::upload).get(diagnostics::list).delete(diagnostics::delete_all),
        );

    let mut v1 = public.merge(authed);
    if !state.config.cors_origins.is_empty() {
        use tower_http::cors::{AllowOrigin, CorsLayer};
        let origins: Vec<HeaderValue> =
            state.config.cors_origins.iter().filter_map(|o| HeaderValue::from_str(o).ok()).collect();
        v1 = v1.layer(
            CorsLayer::new()
                .allow_origin(AllowOrigin::list(origins))
                .allow_methods([Method::GET, Method::POST, Method::PUT, Method::DELETE])
                .allow_headers([
                    header::AUTHORIZATION,
                    header::CONTENT_TYPE,
                    HeaderName::from_static("x-miisiij-protocol"),
                ])
                .max_age(std::time::Duration::from_secs(600)),
        );
    }

    Router::new()
        .route("/healthz", get(healthz))
        .route("/metrics", get(admin::metrics))
        .route("/admin", get(admin::page))
        .route("/admin/client-address", get(admin::client_address))
        .merge(v1)
        .fallback(fallback)
        .layer(middleware::from_fn_with_state(state.clone(), observe))
        .with_state(state)
}
