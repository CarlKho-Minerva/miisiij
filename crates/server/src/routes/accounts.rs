//! Invitations, accounts, devices, users, key packages, device-link
//! rendezvous, recovery blobs and push registration.

use super::delivery::Outbox;
use super::{
    new_token, now_secs, read_body, read_json, sha256, ApiErr, ApiResult, AppState, Auth, KIB, MIB,
};
use axum::body::Body;
use axum::extract::{ConnectInfo, Path, Query, Request, State};
use axum::http::{header, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use miisiij_proto::identity::{base32_lower, is_device_id, is_hex_id, is_username, verify_cert, verify_revocation};
use miisiij_proto::{
    AddDeviceReq, ClaimKeyPackagesReq, ClaimKeyPackagesResp, ClaimedKeyPackage, CreateInviteReq, CreateInviteResp,
    DeviceCert, InviteInfo, InviterInfo, KeyPackageCount, KeyPackageUpload, LinkBlob, PushInfo, PushRegisterReq,
    RegisterReq, RegisterResp, Revocation, ServerInfo, UpdateProfileReq, UploadKeyPackagesReq, UserInfo,
    PROTOCOL_VERSION,
};
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::Deserialize;
use std::net::SocketAddr;

const CERT_FRESHNESS_SECS: u64 = 600;
const LINK_TTL_SECS: u64 = 600;
const MAX_KP_BYTES: usize = 16 * KIB;
const MAX_KP_PER_UPLOAD: usize = 200;
const MAX_ONE_TIME_KP: u64 = 1000;
const MAX_DEVICES_PER_USER: u64 = 32;
const MAX_INVITE_USES: u32 = 1000;
const MAX_INVITE_SECS: u64 = 90 * 24 * 3600;
const DEFAULT_INVITE_SECS: u64 = 7 * 24 * 3600;
const BACKUP_LIMIT: usize = MIB;
const ACCOUNT_BODY_LIMIT: usize = 4 * MIB;

/// `u` + 26 lowercase base32 characters (128 bits).
pub fn is_user_id(s: &str) -> bool {
    s.len() == 27 && s.starts_with('u') && s[1..].bytes().all(|b| b.is_ascii_lowercase() || (b'2'..=b'7').contains(&b))
}

fn valid_display_name(s: &str) -> bool {
    s.chars().count() <= 64 && !s.chars().any(char::is_control)
}

fn valid_invite_code(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric())
}

// ---------------------------------------------------------------------------
// Info and invitations
// ---------------------------------------------------------------------------

/// Whether a person without an invitation could register right now: the
/// switch is on and the account cap is not reached. A database error reads
/// as "no", so the door fails shut.
async fn open_signup_available(state: &AppState) -> bool {
    let door = state.config.open_signup;
    if !door.enabled {
        return false;
    }
    match state.db.call(|c| count_accounts(c)).await {
        Ok(n) => n < door.max_accounts,
        Err(e) => {
            tracing::error!(error = %e, "could not count accounts for open sign-up");
            false
        }
    }
}

fn count_accounts(c: &Connection) -> rusqlite::Result<u64> {
    c.query_row("SELECT COUNT(*) FROM users", [], |r| r.get::<_, i64>(0)).map(|n| n.max(0) as u64)
}

pub async fn info(State(state): State<AppState>) -> Json<ServerInfo> {
    let name = state
        .config
        .public_url
        .as_deref()
        .and_then(|u| u.split("://").nth(1))
        .map(|h| h.split('/').next().unwrap_or(h).to_string())
        .unwrap_or_else(|| "miisiij".into());
    Json(ServerInfo {
        name,
        protocol: PROTOCOL_VERSION,
        version: env!("CARGO_PKG_VERSION").to_string(),
        max_blob_bytes: state.config.max_blob_bytes,
        calls_enabled: state.config.livekit.is_some(),
        push: PushInfo { apns: state.push.is_some(), fcm: false },
        open_signup: open_signup_available(&state).await,
        max_archive_bytes: state.config.archive_max_bytes,
    })
}

/// Creates an invitation. Codes are stored only as SHA-256 hashes.
pub fn insert_invite(c: &Connection, inviter: Option<&str>, max_uses: u32, expires_in: u64) -> rusqlite::Result<CreateInviteResp> {
    let code = base32_lower(&super::random_bytes::<16>());
    let now = now_secs();
    let expires_at = now + expires_in;
    c.execute(
        "INSERT INTO invites (code_hash, inviter, max_uses, uses, created_at, expires_at) VALUES (?1, ?2, ?3, 0, ?4, ?5)",
        params![sha256(code.as_bytes()).to_vec(), inviter, max_uses, now, expires_at],
    )?;
    Ok(CreateInviteResp { code, expires_at })
}

pub async fn create_invite(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<CreateInviteResp>> {
    let req: CreateInviteReq = read_json(body, KIB).await?;
    let max_uses = req.max_uses.unwrap_or(1);
    let expires_in = req.expires_in.unwrap_or(DEFAULT_INVITE_SECS);
    if !(1..=MAX_INVITE_USES).contains(&max_uses) {
        return Err(ApiErr::bad_request(format!("max_uses must be 1 to {MAX_INVITE_USES}")));
    }
    if !(60..=MAX_INVITE_SECS).contains(&expires_in) {
        return Err(ApiErr::bad_request("expires_in must be 60 seconds to 90 days"));
    }
    let resp = state.db.call(move |c| insert_invite(c, Some(&auth.user_id), max_uses, expires_in)).await?;
    Ok(Json(resp))
}

pub async fn invite_info(State(state): State<AppState>, Path(code): Path<String>) -> ApiResult<Json<InviteInfo>> {
    if !valid_invite_code(&code) {
        return Ok(Json(InviteInfo { valid: false, inviter: None }));
    }
    let info = state
        .db
        .call(move |c| -> rusqlite::Result<InviteInfo> {
            let row: Option<(Option<String>, u32, u32, u64)> = c
                .query_row(
                    "SELECT inviter, max_uses, uses, expires_at FROM invites WHERE code_hash = ?1",
                    params![sha256(code.as_bytes()).to_vec()],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?;
            let Some((inviter, max_uses, uses, expires_at)) = row else {
                return Ok(InviteInfo { valid: false, inviter: None });
            };
            if uses >= max_uses || expires_at <= now_secs() {
                return Ok(InviteInfo { valid: false, inviter: None });
            }
            let inviter = match inviter {
                Some(uid) => c
                    .query_row("SELECT user_id, username, display_name FROM users WHERE user_id = ?1", params![uid], |r| {
                        Ok(InviterInfo { user_id: r.get(0)?, username: r.get(1)?, display_name: r.get(2)? })
                    })
                    .optional()?,
                None => None,
            };
            Ok(InviteInfo { valid: true, inviter })
        })
        .await?;
    Ok(Json(info))
}

// ---------------------------------------------------------------------------
// Registration and devices
// ---------------------------------------------------------------------------

fn store_key_packages(tx: &Transaction<'_>, device_id: &str, kps: &[KeyPackageUpload]) -> ApiResult<()> {
    if kps.len() > MAX_KP_PER_UPLOAD {
        return Err(ApiErr::bad_request(format!("at most {MAX_KP_PER_UPLOAD} key packages per upload")));
    }
    if kps.iter().any(|k| k.kp.is_empty() || k.kp.len() > MAX_KP_BYTES) {
        return Err(ApiErr::bad_request("a key package is empty or larger than 16 KiB"));
    }
    let one_time_new = kps.iter().filter(|k| !k.last_resort).count() as u64;
    let have: u64 = tx.query_row(
        "SELECT COUNT(*) FROM key_packages WHERE device_id = ?1 AND last_resort = 0",
        params![device_id],
        |r| r.get(0),
    )?;
    if have + one_time_new > MAX_ONE_TIME_KP {
        return Err(ApiErr::bad_request(format!("at most {MAX_ONE_TIME_KP} one-time key packages per device")));
    }
    for k in kps {
        if k.last_resort {
            tx.execute("DELETE FROM key_packages WHERE device_id = ?1 AND last_resort = 1", params![device_id])?;
        }
        tx.prepare_cached("INSERT INTO key_packages (device_id, kp, last_resort) VALUES (?1, ?2, ?3)")?
            .execute(params![device_id, k.kp, k.last_resort])?;
    }
    Ok(())
}

fn device_id_seen(tx: &Transaction<'_>, device_id: &str) -> rusqlite::Result<bool> {
    Ok(tx
        .query_row("SELECT 1 FROM seen_device_ids WHERE device_id = ?1", params![device_id], |_| Ok(()))
        .optional()?
        .is_some())
}

fn insert_device(tx: &Transaction<'_>, cert: &DeviceCert, token_hash: &[u8]) -> ApiResult<()> {
    let json = serde_json::to_string(cert).map_err(|_| ApiErr::internal())?;
    tx.execute("INSERT INTO seen_device_ids (device_id) VALUES (?1)", params![cert.device_id])?;
    tx.execute(
        "INSERT INTO devices (device_id, user_id, cert_json, token_hash, next_seq, created_at) VALUES (?1, ?2, ?3, ?4, 1, ?5)",
        params![cert.device_id, cert.user_id, json, token_hash, now_secs()],
    )?;
    Ok(())
}

/// How a registration is let in.
enum Door {
    /// With an invitation code (its SHA-256).
    Invite(Vec<u8>),
    /// Without one: open sign-up, counted against this address hash today.
    Open { day: u64, addr_hash: Vec<u8>, max_accounts: u64, per_day: u32, retry_after: u64 },
}

pub async fn register(State(state): State<AppState>, request: Request) -> ApiResult<Json<RegisterResp>> {
    let peer = request.extensions().get::<ConnectInfo<SocketAddr>>().map(|c| c.0);
    let addr = super::strict_client_ip(&state, request.headers(), peer);
    let req: RegisterReq = read_json(request.into_body(), ACCOUNT_BODY_LIMIT).await?;
    // An empty invitation means "no invitation". Anything else must be a
    // well-formed code, and an invitation never touches the open door.
    let door = if req.invite.is_empty() {
        let open = state.config.open_signup;
        if !open.enabled {
            return Err(ApiErr::signup_closed());
        }
        let Some(ip) = addr else { return Err(ApiErr::signup_address_unknown()) };
        let now = now_secs();
        let day = crate::signup::day_of(now);
        Door::Open {
            day,
            addr_hash: state.signup_key.hash(day, ip),
            max_accounts: open.max_accounts,
            per_day: open.per_ip_per_day,
            retry_after: crate::signup::secs_until_tomorrow(now),
        }
    } else if valid_invite_code(&req.invite) {
        Door::Invite(sha256(req.invite.as_bytes()).to_vec())
    } else {
        return Err(ApiErr::invite_invalid());
    };
    let resp = state
        .db
        .call(move |c| -> ApiResult<RegisterResp> {
            // The cap and the daily count are read inside the same IMMEDIATE
            // transaction as the insert, so two sign-ups at once cannot both
            // take the last place.
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            match &door {
                Door::Invite(code_hash) => {
                    let invite: Option<(u32, u32, u64)> = tx
                        .query_row(
                            "SELECT max_uses, uses, expires_at FROM invites WHERE code_hash = ?1",
                            params![code_hash],
                            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                        )
                        .optional()?;
                    match invite {
                        Some((max, uses, exp)) if uses < max && exp > now_secs() => {}
                        _ => return Err(ApiErr::invite_invalid()),
                    }
                }
                Door::Open { day, addr_hash, max_accounts, per_day, retry_after } => {
                    if count_accounts(&tx)? >= *max_accounts {
                        return Err(ApiErr::signup_full());
                    }
                    let used: u32 = tx
                        .query_row(
                            "SELECT count FROM signup_counts WHERE day = ?1 AND addr_hash = ?2",
                            params![day, addr_hash],
                            |r| r.get(0),
                        )
                        .optional()?
                        .unwrap_or(0);
                    if used >= *per_day {
                        return Err(ApiErr::signup_limited(*retry_after));
                    }
                }
            }
            if !is_username(&req.username) {
                return Err(ApiErr::bad_request("username must be 3 to 24 characters of [a-z0-9_]"));
            }
            if !valid_display_name(&req.display_name) {
                return Err(ApiErr::bad_request("display_name must be at most 64 characters, no control characters"));
            }
            if !verify_cert(&req.cert) {
                return Err(ApiErr::bad_request("invalid device certificate"));
            }
            let user_exists = tx
                .query_row("SELECT 1 FROM users WHERE user_id = ?1", params![req.cert.user_id], |_| Ok(()))
                .optional()?
                .is_some();
            if user_exists {
                return Err(ApiErr::forbidden("this identity key already has an account; add a device instead"));
            }
            let taken = tx
                .query_row("SELECT 1 FROM users WHERE username = ?1", params![req.username], |_| Ok(()))
                .optional()?
                .is_some();
            if taken {
                return Err(ApiErr::conflict("username_taken", "username taken"));
            }
            if device_id_seen(&tx, &req.cert.device_id)? {
                return Err(ApiErr::conflict("device_exists", "device id already used"));
            }
            tx.execute(
                "INSERT INTO users (user_id, username, display_name, aik_pub, created_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![req.cert.user_id, req.username, req.display_name, req.cert.aik_pub, now_secs()],
            )?;
            let (token, hash) = new_token();
            insert_device(&tx, &req.cert, &hash)?;
            store_key_packages(&tx, &req.cert.device_id, &req.key_packages)?;
            match &door {
                Door::Invite(code_hash) => {
                    tx.execute("UPDATE invites SET uses = uses + 1 WHERE code_hash = ?1", params![code_hash])?;
                }
                Door::Open { day, addr_hash, .. } => {
                    tx.execute(
                        "INSERT INTO signup_counts (day, addr_hash, count) VALUES (?1, ?2, 1)
                         ON CONFLICT(day, addr_hash) DO UPDATE SET count = count + 1",
                        params![day, addr_hash],
                    )?;
                }
            }
            tx.commit()?;
            Ok(RegisterResp { user_id: req.cert.user_id, device_id: req.cert.device_id, token })
        })
        .await?;
    Ok(Json(resp))
}

pub async fn add_device(State(state): State<AppState>, body: Body) -> ApiResult<Json<RegisterResp>> {
    let req: AddDeviceReq = read_json(body, ACCOUNT_BODY_LIMIT).await?;
    if !verify_cert(&req.cert) {
        return Err(ApiErr::bad_request("invalid device certificate"));
    }
    if now_secs().abs_diff(req.cert.created_at) > CERT_FRESHNESS_SECS {
        return Err(ApiErr::forbidden("certificate created_at is not within 10 minutes of the server clock"));
    }
    let hub = state.hub.clone();
    let metrics = state.metrics.clone();
    // A notice is not a message, so offline devices get no push wake-up.
    let resp = state
        .db
        .call(move |c| -> ApiResult<RegisterResp> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let aik: Option<Vec<u8>> = tx
                .query_row("SELECT aik_pub FROM users WHERE user_id = ?1", params![req.cert.user_id], |r| r.get(0))
                .optional()?;
            let Some(aik) = aik else { return Err(ApiErr::not_found()) };
            if aik != req.cert.aik_pub {
                return Err(ApiErr::forbidden("certificate identity key does not match the account"));
            }
            if device_id_seen(&tx, &req.cert.device_id)? {
                return Err(ApiErr::conflict("device_exists", "device id already used"));
            }
            let count: u64 =
                tx.query_row("SELECT COUNT(*) FROM devices WHERE user_id = ?1", params![req.cert.user_id], |r| r.get(0))?;
            if count >= MAX_DEVICES_PER_USER {
                return Err(ApiErr::forbidden(format!("at most {MAX_DEVICES_PER_USER} devices per account")));
            }
            let (token, hash) = new_token();
            insert_device(&tx, &req.cert, &hash)?;
            store_key_packages(&tx, &req.cert.device_id, &req.key_packages)?;
            let mut outbox = Outbox::default();
            outbox.devices_changed(&tx, &req.cert.user_id, std::slice::from_ref(&req.cert.device_id), super::now_ms())?;
            tx.commit()?;
            outbox.flush(&hub, &metrics);
            Ok(RegisterResp { user_id: req.cert.user_id, device_id: req.cert.device_id, token })
        })
        .await?;
    Ok(Json(resp))
}

// ---------------------------------------------------------------------------
// Users, profile, devices
// ---------------------------------------------------------------------------

fn user_info(c: &Connection, user_id: &str) -> rusqlite::Result<Option<UserInfo>> {
    let base: Option<(String, String, String, Vec<u8>)> = c
        .query_row(
            "SELECT user_id, username, display_name, aik_pub FROM users WHERE user_id = ?1",
            params![user_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?;
    let Some((user_id, username, display_name, aik_pub)) = base else { return Ok(None) };
    let devices: Vec<DeviceCert> = c
        .prepare_cached("SELECT cert_json FROM devices WHERE user_id = ?1 ORDER BY created_at, device_id")?
        .query_map(params![user_id], |r| r.get::<_, String>(0))?
        .filter_map(|j| j.ok().and_then(|j| serde_json::from_str(&j).ok()))
        .collect();
    let revoked: Vec<Revocation> = c
        .prepare_cached("SELECT json FROM revocations WHERE user_id = ?1 ORDER BY rowid")?
        .query_map(params![user_id], |r| r.get::<_, String>(0))?
        .filter_map(|j| j.ok().and_then(|j| serde_json::from_str(&j).ok()))
        .collect();
    Ok(Some(UserInfo { user_id, username, display_name, aik_pub, devices, revoked }))
}

pub async fn user_get(State(state): State<AppState>, _auth: Auth, Path(user_id): Path<String>) -> ApiResult<Json<UserInfo>> {
    if !is_user_id(&user_id) {
        return Err(ApiErr::not_found());
    }
    let info = state.db.call(move |c| user_info(c, &user_id)).await?;
    info.map(Json).ok_or_else(ApiErr::not_found)
}

#[derive(Deserialize)]
pub struct LookupQuery {
    username: Option<String>,
}

/// Whether any device of `a` and any device of `b` are in the same group.
fn shares_a_conversation(c: &Connection, a: &str, b: &str) -> rusqlite::Result<bool> {
    Ok(c.prepare_cached(
        "SELECT 1 FROM devices da
         JOIN group_members ma ON ma.device_id = da.device_id
         JOIN group_members mb ON mb.group_id = ma.group_id
         JOIN devices db ON db.device_id = mb.device_id
         WHERE da.user_id = ?1 AND db.user_id = ?2 LIMIT 1",
    )?
    .query_row(params![a, b], |_| Ok(()))
    .optional()?
    .is_some())
}

/// By exact username. With `MIISIIJ_USER_LOOKUP=shared` a person is found
/// only by themselves or by someone who already shares a conversation with
/// them; anyone else gets exactly what a username that does not exist gets
/// (404 `not_found`, same body), and both paths run the same two queries,
/// so the answer cannot be used to learn whether a name is taken.
pub async fn user_lookup(State(state): State<AppState>, auth: Auth, Query(q): Query<LookupQuery>) -> ApiResult<Json<UserInfo>> {
    let username = q.username.unwrap_or_default();
    if !is_username(&username) {
        return Err(ApiErr::not_found());
    }
    let shared_only = state.config.user_lookup == crate::config::UserLookup::Shared;
    let info = state
        .db
        .call(move |c| -> rusqlite::Result<Option<UserInfo>> {
            let uid: Option<String> = c
                .query_row("SELECT user_id FROM users WHERE username = ?1", params![username], |r| r.get(0))
                .optional()?;
            let target = uid.clone().unwrap_or_default();
            let shared = shares_a_conversation(c, &auth.user_id, &target)?;
            match uid {
                Some(uid) if !shared_only || shared || uid == auth.user_id => user_info(c, &uid),
                _ => Ok(None),
            }
        })
        .await?;
    info.map(Json).ok_or_else(ApiErr::not_found)
}

pub async fn devices_list(State(state): State<AppState>, auth: Auth) -> ApiResult<Json<UserInfo>> {
    let info = state.db.call(move |c| user_info(c, &auth.user_id)).await?;
    info.map(Json).ok_or_else(ApiErr::unauthorized)
}

pub async fn profile_put(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<StatusCode> {
    let req: UpdateProfileReq = read_json(body, 4 * KIB).await?;
    if !valid_display_name(&req.display_name) {
        return Err(ApiErr::bad_request("display_name must be at most 64 characters, no control characters"));
    }
    state
        .db
        .call(move |c| c.execute("UPDATE users SET display_name = ?1 WHERE user_id = ?2", params![req.display_name, auth.user_id]))
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn device_revoke(
    State(state): State<AppState>,
    auth: Auth,
    Path(device_id): Path<String>,
    body: Body,
) -> ApiResult<StatusCode> {
    let rev: Revocation = read_json(body, 4 * KIB).await?;
    if !is_device_id(&device_id) || rev.device_id != device_id {
        return Err(ApiErr::bad_request("revocation device_id does not match the path"));
    }
    if rev.user_id != auth.user_id {
        return Err(ApiErr::forbidden("a device can only be revoked by its own account"));
    }
    let hub = state.hub.clone();
    let metrics = state.metrics.clone();
    let target = device_id.clone();
    let revoked = state
        .db
        .call(move |c| -> ApiResult<bool> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let aik: Vec<u8> =
                tx.query_row("SELECT aik_pub FROM users WHERE user_id = ?1", params![auth.user_id], |r| r.get(0))?;
            if !verify_revocation(&rev, &aik) {
                return Err(ApiErr::bad_request("invalid revocation signature"));
            }
            let already = tx
                .query_row("SELECT 1 FROM revocations WHERE device_id = ?1", params![target], |_| Ok(()))
                .optional()?
                .is_some();
            if already {
                return Ok(false);
            }
            let owner: Option<String> = tx
                .query_row("SELECT user_id FROM devices WHERE device_id = ?1", params![target], |r| r.get(0))
                .optional()?;
            if owner.as_deref() != Some(auth.user_id.as_str()) {
                return Err(ApiErr::not_found());
            }
            let mut outbox = Outbox::default();
            outbox.devices_changed(&tx, &auth.user_id, std::slice::from_ref(&target), super::now_ms())?;
            // Cascades: token, mailbox, key packages, push tokens, group
            // membership, idempotency records, link blobs, diagnostics rows.
            tx.execute("DELETE FROM devices WHERE device_id = ?1", params![target])?;
            let json = serde_json::to_string(&rev).map_err(|_| ApiErr::internal())?;
            tx.execute(
                "INSERT INTO revocations (device_id, user_id, json) VALUES (?1, ?2, ?3)",
                params![target, auth.user_id, json],
            )?;
            tx.commit()?;
            outbox.flush(&hub, &metrics);
            hub.disconnect(&target);
            Ok(true)
        })
        .await?;
    if revoked {
        super::diagnostics::remove_device_files(&state.config.data_dir, &device_id).await;
    }
    Ok(StatusCode::NO_CONTENT)
}

pub async fn account_delete(State(state): State<AppState>, auth: Auth) -> ApiResult<StatusCode> {
    let uid = auth.user_id.clone();
    let hub = state.hub.clone();
    let metrics = state.metrics.clone();
    let devices = state
        .db
        .call(move |c| -> ApiResult<Vec<String>> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let devices: Vec<String> = tx
                .prepare("SELECT device_id FROM devices WHERE user_id = ?1")?
                .query_map(params![auth.user_id], |r| r.get(0))?
                .collect::<Result<_, _>>()?;
            let mut outbox = Outbox::default();
            outbox.devices_changed(&tx, &auth.user_id, &devices, super::now_ms())?;
            // Cascades to devices (and everything per device), revocations,
            // the backup, the archive row and invitations this user created.
            tx.execute("DELETE FROM users WHERE user_id = ?1", params![auth.user_id])?;
            tx.commit()?;
            outbox.flush(&hub, &metrics);
            for d in &devices {
                hub.disconnect(d);
            }
            Ok(devices)
        })
        .await?;
    for d in &devices {
        super::diagnostics::remove_device_files(&state.config.data_dir, d).await;
    }
    super::archive::remove_account(&state.config.data_dir, &uid).await;
    Ok(StatusCode::NO_CONTENT)
}

// ---------------------------------------------------------------------------
// Key packages
// ---------------------------------------------------------------------------

fn kp_count_of(c: &Connection, device_id: &str) -> rusqlite::Result<KeyPackageCount> {
    let (one_time, last_resort): (u32, u32) = c.query_row(
        "SELECT COALESCE(SUM(last_resort = 0), 0), COALESCE(SUM(last_resort = 1), 0) FROM key_packages WHERE device_id = ?1",
        params![device_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(KeyPackageCount { one_time, last_resort: last_resort > 0 })
}

pub async fn kp_upload(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<KeyPackageCount>> {
    let req: UploadKeyPackagesReq = read_json(body, ACCOUNT_BODY_LIMIT).await?;
    let count = state
        .db
        .call(move |c| -> ApiResult<KeyPackageCount> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            store_key_packages(&tx, &auth.device_id, &req.key_packages)?;
            let count = kp_count_of(&tx, &auth.device_id)?;
            tx.commit()?;
            Ok(count)
        })
        .await?;
    Ok(Json(count))
}

pub async fn kp_count(State(state): State<AppState>, auth: Auth) -> ApiResult<Json<KeyPackageCount>> {
    Ok(Json(state.db.call(move |c| kp_count_of(c, &auth.device_id)).await?))
}

pub async fn kp_claim(State(state): State<AppState>, _auth: Auth, body: Body) -> ApiResult<Json<ClaimKeyPackagesResp>> {
    let req: ClaimKeyPackagesReq = read_json(body, 64 * KIB).await?;
    if req.device_ids.len() > MAX_KP_PER_UPLOAD || req.device_ids.iter().any(|d| !is_device_id(d)) {
        return Err(ApiErr::bad_request("device_ids must be at most 200 valid device ids"));
    }
    let mut ids = req.device_ids;
    let mut seen = std::collections::HashSet::new();
    ids.retain(|d| seen.insert(d.clone()));
    let resp = state
        .db
        .call(move |c| -> rusqlite::Result<ClaimKeyPackagesResp> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let mut out = Vec::new();
            for d in ids {
                let one: Option<(i64, Vec<u8>)> = tx
                    .prepare_cached(
                        "SELECT id, kp FROM key_packages WHERE device_id = ?1 AND last_resort = 0 ORDER BY id LIMIT 1",
                    )?
                    .query_row(params![d], |r| Ok((r.get(0)?, r.get(1)?)))
                    .optional()?;
                let kp = match one {
                    Some((id, kp)) => {
                        tx.prepare_cached("DELETE FROM key_packages WHERE id = ?1")?.execute(params![id])?;
                        Some(kp)
                    }
                    None => tx
                        .prepare_cached("SELECT kp FROM key_packages WHERE device_id = ?1 AND last_resort = 1")?
                        .query_row(params![d], |r| r.get(0))
                        .optional()?,
                };
                if let Some(kp) = kp {
                    out.push(ClaimedKeyPackage { device_id: d, kp });
                }
            }
            tx.commit()?;
            Ok(ClaimKeyPackagesResp { key_packages: out })
        })
        .await?;
    Ok(Json(resp))
}

// ---------------------------------------------------------------------------
// Device-link rendezvous
// ---------------------------------------------------------------------------

pub async fn link_put(
    State(state): State<AppState>,
    auth: Auth,
    Path(link_id): Path<String>,
    body: Body,
) -> ApiResult<StatusCode> {
    if !is_hex_id(&link_id) {
        return Err(ApiErr::bad_request("link_id must be 32 lowercase hex characters"));
    }
    let blob: LinkBlob = read_json(body, 64 * KIB).await?;
    if blob.sealed.is_empty() {
        return Err(ApiErr::bad_request("empty link blob"));
    }
    state
        .db
        .call(move |c| -> ApiResult<()> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let now = now_secs();
            let existing: Option<(String, u64)> = tx
                .query_row("SELECT device_id, created_at FROM links WHERE link_id = ?1", params![link_id], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .optional()?;
            if let Some((owner, created)) = existing {
                if owner != auth.device_id && created + LINK_TTL_SECS > now {
                    return Err(ApiErr::forbidden("this link id is in use"));
                }
            }
            tx.execute(
                "INSERT OR REPLACE INTO links (link_id, device_id, sealed, created_at) VALUES (?1, ?2, ?3, ?4)",
                params![link_id, auth.device_id, blob.sealed, now],
            )?;
            tx.commit()?;
            Ok(())
        })
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn link_get(State(state): State<AppState>, Path(link_id): Path<String>) -> ApiResult<Json<LinkBlob>> {
    if !is_hex_id(&link_id) {
        return Err(ApiErr::not_found());
    }
    let row = state
        .db
        .call(move |c| -> rusqlite::Result<Option<(Vec<u8>, u64)>> {
            c.query_row("DELETE FROM links WHERE link_id = ?1 RETURNING sealed, created_at", params![link_id], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()
        })
        .await?;
    match row {
        Some((sealed, created)) if created + LINK_TTL_SECS > now_secs() => Ok(Json(LinkBlob { sealed })),
        _ => Err(ApiErr::not_found()),
    }
}

// ---------------------------------------------------------------------------
// Recovery blob
// ---------------------------------------------------------------------------

pub async fn backup_put(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<StatusCode> {
    let data = read_body(body, BACKUP_LIMIT).await?;
    if data.is_empty() {
        return Err(ApiErr::bad_request("empty backup"));
    }
    state
        .db
        .call(move |c| {
            c.execute(
                "INSERT INTO backups (user_id, data, updated_at) VALUES (?1, ?2, ?3)
                 ON CONFLICT(user_id) DO UPDATE SET data = excluded.data, updated_at = excluded.updated_at",
                params![auth.user_id, data, now_secs()],
            )
        })
        .await?;
    Ok(StatusCode::NO_CONTENT)
}

pub async fn backup_get(State(state): State<AppState>, Path(user_id): Path<String>) -> ApiResult<Response> {
    if !is_user_id(&user_id) {
        return Err(ApiErr::not_found());
    }
    let data: Option<Vec<u8>> = state
        .db
        .call(move |c| {
            c.query_row("SELECT data FROM backups WHERE user_id = ?1", params![user_id], |r| r.get(0)).optional()
        })
        .await?;
    let data = data.ok_or_else(ApiErr::not_found)?;
    Ok(([(header::CONTENT_TYPE, "application/octet-stream")], data).into_response())
}

// ---------------------------------------------------------------------------
// Push registration
// ---------------------------------------------------------------------------

fn valid_token(t: &Option<String>, hex_only: bool) -> bool {
    match t {
        None => true,
        Some(s) => {
            (1..=512).contains(&s.len())
                && s.bytes().all(|b| {
                    if hex_only {
                        b.is_ascii_hexdigit()
                    } else {
                        b.is_ascii_alphanumeric() || b"-_:.".contains(&b)
                    }
                })
        }
    }
}

pub async fn push_put(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<StatusCode> {
    let req: PushRegisterReq = read_json(body, 8 * KIB).await?;
    if !matches!(req.platform.as_str(), "ios" | "android" | "web") {
        return Err(ApiErr::bad_request("platform must be ios, android or web"));
    }
    if !matches!(req.environment.as_deref(), None | Some("development") | Some("production")) {
        return Err(ApiErr::bad_request("environment must be development or production"));
    }
    if !valid_token(&req.apns_token, true) || !valid_token(&req.apns_voip_token, true) || !valid_token(&req.fcm_token, false) {
        return Err(ApiErr::bad_request("invalid push token"));
    }
    if let Some(b) = &req.bundle_id {
        if b.is_empty() || b.len() > 155 || !b.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'.' || c == b'-') {
            return Err(ApiErr::bad_request("invalid bundle_id"));
        }
    }
    state
        .db
        .call(move |c| {
            c.execute(
                "INSERT OR REPLACE INTO push_tokens
                 (device_id, platform, environment, apns_token, apns_voip_token, fcm_token, bundle_id, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    auth.device_id,
                    req.platform,
                    req.environment,
                    req.apns_token.map(|t| t.to_ascii_lowercase()),
                    req.apns_voip_token.map(|t| t.to_ascii_lowercase()),
                    req.fcm_token,
                    req.bundle_id,
                    now_secs()
                ],
            )
        })
        .await?;
    Ok(StatusCode::NO_CONTENT)
}
