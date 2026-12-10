//! Groups, `/v1/send`, the mailbox and acknowledgements.

use super::{now_ms, read_json, ApiErr, ApiResult, AppState, Auth, KIB, MIB};
use crate::metrics::Metrics;
use crate::push::PushJob;
use crate::ws::Hub;
use axum::body::Body;
use axum::extract::{Query, State};
use axum::http::StatusCode;
use axum::Json;
use miisiij_proto::identity::{is_device_id, is_hex_id};
use miisiij_proto::{AckReq, CreateGroupReq, Envelope, Kind, MailboxResp, Notice, SendReq, SendResp};
use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::Deserialize;
use std::collections::HashSet;

/// A send carries one MLS message, plus one Welcome per added device.
pub const SEND_LIMIT: usize = 8 * MIB;
const MAX_ADDS_PER_COMMIT: usize = 1000;

pub fn kind_str(k: Kind) -> &'static str {
    match k {
        Kind::App => "app",
        Kind::Commit => "commit",
        Kind::Proposal => "proposal",
        Kind::Welcome => "welcome",
        Kind::Notice => "notice",
    }
}

pub fn kind_parse(s: &str) -> Kind {
    match s {
        "app" => Kind::App,
        "commit" => Kind::Commit,
        "proposal" => Kind::Proposal,
        "welcome" => Kind::Welcome,
        _ => Kind::Notice,
    }
}

/// Envelopes stored in a transaction, to be pushed to open sockets once it
/// has committed.
#[derive(Default)]
pub struct Outbox {
    items: Vec<(String, Envelope)>,
}

impl Outbox {
    /// Appends one item to a device's mailbox inside `tx`.
    #[allow(clippy::too_many_arguments)]
    pub fn store(
        &mut self,
        tx: &Transaction<'_>,
        device_id: &str,
        group_id: &str,
        sender: &str,
        kind: Kind,
        epoch: u64,
        payload: &[u8],
        ts: u64,
    ) -> rusqlite::Result<()> {
        let seq: u64 = tx
            .prepare_cached("UPDATE devices SET next_seq = next_seq + 1 WHERE device_id = ?1 RETURNING next_seq - 1")?
            .query_row(params![device_id], |r| r.get(0))?;
        tx.prepare_cached(
            "INSERT INTO mailbox (device_id, seq, group_id, sender_device, kind, epoch, payload, ts)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        )?
        .execute(params![device_id, seq, group_id, sender, kind_str(kind), epoch, payload, ts])?;
        self.items.push((
            device_id.to_string(),
            Envelope {
                seq,
                group_id: group_id.to_string(),
                sender_device: sender.to_string(),
                kind,
                epoch,
                payload: payload.to_vec(),
                ts,
                ephemeral: false,
            },
        ));
        Ok(())
    }

    /// Queues `Notice::DevicesChanged{user_id}` for every device that shares
    /// a group with any device of `user_id`, and for the user's own other
    /// devices even when they share no group yet, except `exclude`.
    pub fn devices_changed(
        &mut self,
        tx: &Transaction<'_>,
        user_id: &str,
        exclude: &[String],
        ts: u64,
    ) -> rusqlite::Result<()> {
        let targets: Vec<String> = tx
            .prepare_cached(
                "SELECT gm2.device_id
                 FROM devices d
                 JOIN group_members gm1 ON gm1.device_id = d.device_id
                 JOIN group_members gm2 ON gm2.group_id = gm1.group_id
                 WHERE d.user_id = ?1
                 UNION
                 SELECT device_id FROM devices WHERE user_id = ?1
                 ORDER BY 1",
            )?
            .query_map(params![user_id], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        let payload = serde_json::to_vec(&Notice::DevicesChanged { user_id: user_id.to_string() })
            .expect("notice serializes");
        for d in targets.iter().filter(|d| !exclude.contains(d)) {
            self.store(tx, d, "", "", Kind::Notice, 0, &payload, ts)?;
        }
        Ok(())
    }

    /// Pushes everything to open sockets, in insertion order. Returns the
    /// devices that had no socket open.
    pub fn flush(self, hub: &Hub, metrics: &Metrics) -> Vec<String> {
        let mut offline = Vec::new();
        for (d, e) in &self.items {
            if !hub.deliver(d, e, metrics) && !offline.contains(d) {
                offline.push(d.clone());
            }
        }
        offline
    }
}

fn is_member(c: &Connection, group_id: &str, device_id: &str) -> rusqlite::Result<bool> {
    Ok(c
        .prepare_cached("SELECT 1 FROM group_members WHERE group_id = ?1 AND device_id = ?2")?
        .query_row(params![group_id, device_id], |_| Ok(()))
        .optional()?
        .is_some())
}

pub fn require_member(c: &Connection, group_id: &str, device_id: &str) -> ApiResult<()> {
    if is_member(c, group_id, device_id)? {
        Ok(())
    } else {
        Err(ApiErr::not_member())
    }
}

// ---------------------------------------------------------------------------
// POST /v1/groups
// ---------------------------------------------------------------------------

pub async fn create_group(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<StatusCode> {
    let req: CreateGroupReq = read_json(body, 4 * KIB).await?;
    if !is_hex_id(&req.group_id) {
        return Err(ApiErr::bad_request("group_id must be 32 lowercase hex characters"));
    }
    state
        .db
        .call(move |c| -> ApiResult<StatusCode> {
            let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let creator: Option<String> = tx
                .query_row("SELECT creator_device FROM groups WHERE group_id = ?1", params![req.group_id], |r| r.get(0))
                .optional()?;
            match creator {
                Some(c) if c == auth.device_id => return Ok(StatusCode::NO_CONTENT),
                Some(_) => return Err(ApiErr::conflict("group_exists", "a group with this id exists")),
                None => {}
            }
            tx.execute(
                "INSERT INTO groups (group_id, epoch, creator_device, created_at) VALUES (?1, 0, ?2, ?3)",
                params![req.group_id, auth.device_id, super::now_secs()],
            )?;
            tx.execute(
                "INSERT INTO group_members (group_id, device_id) VALUES (?1, ?2)",
                params![req.group_id, auth.device_id],
            )?;
            tx.commit()?;
            Ok(StatusCode::NO_CONTENT)
        })
        .await
}

// ---------------------------------------------------------------------------
// POST /v1/send
// ---------------------------------------------------------------------------

fn valid_msg_id(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn validate(req: &SendReq) -> ApiResult<()> {
    if !valid_msg_id(&req.msg_id) {
        return Err(ApiErr::bad_request("msg_id must be 1 to 64 characters of [A-Za-z0-9_-]"));
    }
    if !is_hex_id(&req.group_id) {
        return Err(ApiErr::bad_request("group_id must be 32 lowercase hex characters"));
    }
    if req.payload.is_empty() {
        return Err(ApiErr::bad_request("empty payload"));
    }
    match req.kind {
        Kind::App | Kind::Proposal => {
            if req.commit.is_some() {
                return Err(ApiErr::bad_request("commit metadata is only allowed with kind commit"));
            }
        }
        Kind::Commit => {
            if req.ephemeral {
                return Err(ApiErr::bad_request("a commit cannot be ephemeral"));
            }
            let meta = req.commit.as_ref().ok_or_else(|| ApiErr::bad_request("kind commit needs commit metadata"))?;
            if meta.add.len() > MAX_ADDS_PER_COMMIT {
                return Err(ApiErr::bad_request("too many devices added in one commit"));
            }
            let mut seen = HashSet::new();
            for a in &meta.add {
                if !is_device_id(&a.device_id) || !seen.insert(a.device_id.as_str()) {
                    return Err(ApiErr::bad_request("commit.add has an invalid or repeated device id"));
                }
                if a.welcome.is_empty() {
                    return Err(ApiErr::bad_request("commit.add has an empty welcome"));
                }
            }
            for r in &meta.remove {
                if !is_device_id(r) || seen.contains(r.as_str()) {
                    return Err(ApiErr::bad_request("commit.remove has an invalid device id or one also being added"));
                }
            }
        }
        Kind::Welcome | Kind::Notice => {
            return Err(ApiErr::bad_request("welcome and notice envelopes are produced by the server"));
        }
    }
    Ok(())
}

pub async fn send(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<SendResp>> {
    let req: SendReq = read_json(body, SEND_LIMIT).await?;
    validate(&req)?;
    let notify = req.notify;
    let hub = state.hub.clone();
    let metrics = state.metrics.clone();
    let (resp, offline) =
        state.db.call(move |c| send_tx(c, &hub, &metrics, &auth.device_id, req)).await?;
    if let Some(p) = &state.push {
        p.enqueue(PushJob { device_ids: offline, notify });
    }
    Ok(Json(resp))
}

/// Steps 1 to 6 of "Delivery" in PROTOCOL.md. Runs with exclusive use of the
/// connection, so the epoch compare-and-swap cannot race.
fn send_tx(
    c: &mut Connection,
    hub: &Hub,
    metrics: &Metrics,
    sender: &str,
    req: SendReq,
) -> ApiResult<(SendResp, Vec<String>)> {
    let tx = c.transaction_with_behavior(TransactionBehavior::Immediate)?;
    // Idempotency runs first (coordinator clarification, 2026-12-09): a
    // retry gets its original response even after the sender was removed or
    // its own commit moved the epoch on.
    let prior: Option<SendResp> = tx
        .prepare_cached("SELECT resp_ts, resp_epoch FROM sent WHERE sender_device = ?1 AND msg_id = ?2")?
        .query_row(params![sender, req.msg_id], |r| Ok(SendResp { ts: r.get(0)?, epoch: r.get(1)? }))
        .optional()?;
    if let Some(resp) = prior {
        return Ok((resp, Vec::new()));
    }
    // membership
    require_member(&tx, &req.group_id, sender)?;
    // 3. epoch
    let current: u64 =
        tx.prepare_cached("SELECT epoch FROM groups WHERE group_id = ?1")?.query_row(params![req.group_id], |r| r.get(0))?;
    if current != req.epoch {
        return Err(ApiErr::epoch_conflict(current));
    }
    let ts = now_ms();
    let members: Vec<String> = tx
        .prepare_cached("SELECT device_id FROM group_members WHERE group_id = ?1 AND device_id != ?2 ORDER BY device_id")?
        .query_map(params![req.group_id, sender], |r| r.get(0))?
        .collect::<Result<_, _>>()?;

    let mut outbox = Outbox::default();
    let mut new_epoch = current;
    let ephemeral = req.ephemeral && matches!(req.kind, Kind::App | Kind::Proposal);
    match req.kind {
        Kind::App | Kind::Proposal => {
            if !ephemeral {
                for d in &members {
                    outbox.store(&tx, d, &req.group_id, sender, req.kind, req.epoch, &req.payload, ts)?;
                }
            }
        }
        Kind::Commit => {
            let meta = req.commit.as_ref().expect("validated");
            new_epoch = current + 1;
            for a in &meta.add {
                let exists = tx
                    .prepare_cached("SELECT 1 FROM devices WHERE device_id = ?1")?
                    .query_row(params![a.device_id], |_| Ok(()))
                    .optional()?
                    .is_some();
                if !exists {
                    return Err(ApiErr::bad_request("commit.add names a device that is not registered"));
                }
                if a.device_id == sender || members.contains(&a.device_id) {
                    return Err(ApiErr::bad_request("commit.add names a device that is already a member"));
                }
            }
            tx.prepare_cached("UPDATE groups SET epoch = ?1 WHERE group_id = ?2 AND epoch = ?3")?
                .execute(params![new_epoch, req.group_id, current])?;
            // The commit goes to every pre-commit member, removed ones included.
            for d in &members {
                outbox.store(&tx, d, &req.group_id, sender, Kind::Commit, req.epoch, &req.payload, ts)?;
            }
            for r in &meta.remove {
                tx.prepare_cached("DELETE FROM group_members WHERE group_id = ?1 AND device_id = ?2")?
                    .execute(params![req.group_id, r])?;
            }
            for a in &meta.add {
                tx.prepare_cached("INSERT INTO group_members (group_id, device_id) VALUES (?1, ?2)")?
                    .execute(params![req.group_id, a.device_id])?;
                outbox.store(&tx, &a.device_id, &req.group_id, sender, Kind::Welcome, new_epoch, &a.welcome, ts)?;
            }
        }
        Kind::Welcome | Kind::Notice => unreachable!("rejected by validate"),
    }
    let resp = SendResp { ts, epoch: new_epoch };
    tx.prepare_cached(
        "INSERT INTO sent (sender_device, msg_id, resp_ts, resp_epoch, created_at) VALUES (?1, ?2, ?3, ?4, ?5)",
    )?
    .execute(params![sender, req.msg_id, resp.ts, resp.epoch, super::now_secs()])?;
    tx.commit()?;

    // Still holding the connection: socket order matches seq order.
    let offline = if ephemeral {
        let mut offline = Vec::new();
        let env = Envelope {
            seq: 0,
            group_id: req.group_id.clone(),
            sender_device: sender.to_string(),
            kind: req.kind,
            epoch: req.epoch,
            payload: req.payload,
            ts,
            ephemeral: true,
        };
        for d in &members {
            if !hub.deliver(d, &env, metrics) {
                offline.push(d.clone());
            }
        }
        offline
    } else {
        outbox.flush(hub, metrics)
    };
    Ok((resp, offline))
}

// ---------------------------------------------------------------------------
// Mailbox
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
pub struct MailboxQuery {
    after: Option<u64>,
    limit: Option<u32>,
}

pub async fn mailbox(
    State(state): State<AppState>,
    auth: Auth,
    q: Result<Query<MailboxQuery>, axum::extract::rejection::QueryRejection>,
) -> ApiResult<Json<MailboxResp>> {
    let Query(q) = q.map_err(|_| ApiErr::bad_request("after and limit must be non-negative integers"))?;
    let after = q.after.unwrap_or(0);
    let limit = q.limit.unwrap_or(200).clamp(1, 500);
    let resp = state
        .db
        .call(move |c| -> rusqlite::Result<MailboxResp> {
            let mut st = c.prepare_cached(
                "SELECT seq, group_id, sender_device, kind, epoch, payload, ts FROM mailbox
                 WHERE device_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3",
            )?;
            let mut items: Vec<Envelope> = st
                .query_map(params![auth.device_id, after, limit + 1], |r| {
                    Ok(Envelope {
                        seq: r.get(0)?,
                        group_id: r.get(1)?,
                        sender_device: r.get(2)?,
                        kind: kind_parse(&r.get::<_, String>(3)?),
                        epoch: r.get(4)?,
                        payload: r.get(5)?,
                        ts: r.get(6)?,
                        ephemeral: false,
                    })
                })?
                .collect::<Result<_, _>>()?;
            let more = items.len() > limit as usize;
            items.truncate(limit as usize);
            Ok(MailboxResp { items, more })
        })
        .await?;
    Ok(Json(resp))
}

pub async fn ack(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<StatusCode> {
    let req: AckReq = read_json(body, KIB).await?;
    state
        .db
        .call(move |c| {
            c.prepare_cached("DELETE FROM mailbox WHERE device_id = ?1 AND seq <= ?2")?
                .execute(params![auth.device_id, req.up_to])
        })
        .await?;
    Ok(StatusCode::NO_CONTENT)
}
