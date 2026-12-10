//! WebSocket delivery: a registry of open sockets per device, and the
//! per-socket session loop.

use crate::metrics::Metrics;
use crate::routes::{authenticate, ApiErr, AppState};
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::http::HeaderMap;
use axum::response::Response;
use miisiij_proto::{ClientFrame, Envelope, ServerFrame, PROTOCOL_VERSION};
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::mpsc;
use tokio::time::Instant;

/// Frames queued per socket before it is considered too slow and closed.
/// Stored items stay in the mailbox, so a closed socket loses nothing.
const QUEUE_PER_SOCKET: usize = 1024;
const PING_EVERY: Duration = Duration::from_secs(30);
const IDLE_LIMIT: Duration = Duration::from_secs(90);

struct Conn {
    id: u64,
    tx: mpsc::Sender<String>,
}

#[derive(Default)]
pub struct Hub {
    conns: Mutex<HashMap<String, Vec<Conn>>>,
    next_id: AtomicU64,
}

impl Hub {
    fn lock(&self) -> std::sync::MutexGuard<'_, HashMap<String, Vec<Conn>>> {
        self.conns.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn register(&self, device_id: &str) -> (u64, mpsc::Receiver<String>) {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel(QUEUE_PER_SOCKET);
        self.lock().entry(device_id.to_string()).or_default().push(Conn { id, tx });
        (id, rx)
    }

    fn unregister(&self, device_id: &str, id: u64) {
        let mut m = self.lock();
        if let Some(v) = m.get_mut(device_id) {
            v.retain(|c| c.id != id);
            if v.is_empty() {
                m.remove(device_id);
            }
        }
    }

    pub fn is_online(&self, device_id: &str) -> bool {
        self.lock().contains_key(device_id)
    }

    pub fn open_sockets(&self) -> u64 {
        self.lock().values().map(|v| v.len() as u64).sum()
    }

    /// Queues an envelope on every open socket of `device_id`. Returns true
    /// when at least one socket took it.
    pub fn deliver(&self, device_id: &str, e: &Envelope, metrics: &Metrics) -> bool {
        let mut m = self.lock();
        let Some(conns) = m.get_mut(device_id) else { return false };
        let text = match serde_json::to_string(&ServerFrame::Env { e: e.clone() }) {
            Ok(t) => t,
            Err(_) => return false,
        };
        let mut delivered = false;
        conns.retain(|c| match c.tx.try_send(text.clone()) {
            Ok(()) => {
                delivered = true;
                metrics.ws_frames_sent.fetch_add(1, Ordering::Relaxed);
                true
            }
            Err(mpsc::error::TrySendError::Full(_)) => {
                // Dropping the sender closes the session; the client
                // reconnects and reads its mailbox.
                metrics.ws_dropped_slow.fetch_add(1, Ordering::Relaxed);
                false
            }
            Err(mpsc::error::TrySendError::Closed(_)) => false,
        });
        if conns.is_empty() {
            m.remove(device_id);
        }
        delivered
    }

    /// Closes every socket of a device (revoked or deleted).
    pub fn disconnect(&self, device_id: &str) {
        self.lock().remove(device_id);
    }
}

#[derive(Deserialize)]
pub struct WsQuery {
    token: Option<String>,
}

pub async fn handler(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<WsQuery>,
    ws: Result<WebSocketUpgrade, axum::extract::ws::rejection::WebSocketUpgradeRejection>,
) -> Result<Response, ApiErr> {
    let header_token = crate::routes::bearer(&headers);
    let token = header_token.or(q.token).ok_or_else(ApiErr::unauthorized)?;
    let auth = authenticate(&state, &token).await?;
    let ws = ws.map_err(|_| ApiErr::bad_request("expected a WebSocket upgrade"))?;
    Ok(ws.on_upgrade(move |socket| session(socket, state, auth.device_id)))
}

async fn session(mut socket: WebSocket, state: AppState, device_id: String) {
    let (conn_id, mut rx) = state.hub.register(&device_id);
    let hello = ServerFrame::Hello { protocol: PROTOCOL_VERSION, server_ts: crate::routes::now_ms() };
    let ok = match serde_json::to_string(&hello) {
        Ok(t) => socket.send(Message::Text(t.into())).await.is_ok(),
        Err(_) => false,
    };
    if ok {
        session_loop(&mut socket, &state, &mut rx).await;
    }
    state.hub.unregister(&device_id, conn_id);
}

async fn session_loop(socket: &mut WebSocket, state: &AppState, rx: &mut mpsc::Receiver<String>) {
    let mut ping = tokio::time::interval_at(Instant::now() + PING_EVERY, PING_EVERY);
    let mut last_heard = Instant::now();
    loop {
        tokio::select! {
            out = rx.recv() => match out {
                Some(text) => {
                    if socket.send(Message::Text(text.into())).await.is_err() {
                        return;
                    }
                }
                None => {
                    let _ = socket.send(Message::Close(None)).await;
                    return;
                }
            },
            incoming = socket.recv() => {
                let Some(Ok(msg)) = incoming else { return };
                last_heard = Instant::now();
                match msg {
                    Message::Text(t) => {
                        if let Ok(ClientFrame::Ping) = serde_json::from_str::<ClientFrame>(t.as_str()) {
                            let pong = serde_json::to_string(&ServerFrame::Pong).unwrap_or_default();
                            if socket.send(Message::Text(pong.into())).await.is_err() {
                                return;
                            }
                        }
                    }
                    Message::Close(_) => return,
                    // Ping is answered by axum; Pong and Binary only count as liveness.
                    _ => {}
                }
            },
            _ = ping.tick() => {
                if last_heard.elapsed() > IDLE_LIMIT {
                    let _ = socket.send(Message::Close(None)).await;
                    return;
                }
                if socket.send(Message::Ping(Vec::new().into())).await.is_err() {
                    return;
                }
            },
            _ = state.shutdown.cancelled() => {
                let _ = socket.send(Message::Close(None)).await;
                return;
            }
        }
    }
}
