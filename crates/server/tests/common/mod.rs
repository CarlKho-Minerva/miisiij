//! Shared helpers for the integration tests: real HTTP and WebSocket
//! clients against an in-process `TestServer`, and real Ed25519 certificates.
#![allow(dead_code)]

use ed25519_dalek::{Signer, SigningKey};
use futures_util::{SinkExt, StreamExt};
use miisiij_proto::identity::user_id_from_aik;
use miisiij_proto::*;
use rand::RngCore;
use serde::de::DeserializeOwned;
use serde_json::{json, Value};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs()
}

pub fn rand_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    rand::rngs::OsRng.fill_bytes(&mut v);
    v
}

pub fn hex_id() -> String {
    hex::encode(rand_bytes(16))
}

pub fn device_id() -> String {
    format!("d{}", hex_id())
}

pub fn new_key() -> SigningKey {
    SigningKey::from_bytes(&rand_bytes(32).try_into().unwrap())
}

pub fn cert(aik: &SigningKey, device_id: &str, created_at: u64) -> DeviceCert {
    let aik_pub = aik.verifying_key().to_bytes().to_vec();
    let mut c = DeviceCert {
        user_id: user_id_from_aik(&aik_pub),
        device_id: device_id.to_string(),
        aik_pub,
        sig_pub: new_key().verifying_key().to_bytes().to_vec(),
        created_at,
        aik_sig: vec![],
    };
    c.aik_sig = aik.sign(&c.signing_input()).to_bytes().to_vec();
    c
}

pub fn revocation(aik: &SigningKey, device_id: &str) -> Revocation {
    let user_id = user_id_from_aik(aik.verifying_key().as_bytes());
    let mut r = Revocation { user_id, device_id: device_id.to_string(), revoked_at: now(), aik_sig: vec![] };
    r.aik_sig = aik.sign(&r.signing_input()).to_bytes().to_vec();
    r
}

pub fn kp(n: u8, last_resort: bool) -> KeyPackageUpload {
    KeyPackageUpload { kp: vec![n; 40], last_resort }
}

#[derive(Debug)]
pub struct Resp {
    pub status: u16,
    pub body: Vec<u8>,
    pub headers: reqwest::header::HeaderMap,
}

impl Resp {
    pub fn json<T: DeserializeOwned>(&self) -> T {
        serde_json::from_slice(&self.body)
            .unwrap_or_else(|e| panic!("status {} body {:?}: {e}", self.status, String::from_utf8_lossy(&self.body)))
    }
    pub fn code(&self) -> String {
        self.json::<ApiError>().code
    }
    pub fn ok(self) -> Self {
        assert!((200..300).contains(&self.status), "expected success, got {} {}", self.status, String::from_utf8_lossy(&self.body));
        self
    }
    pub fn expect(self, status: u16, code: &str) -> Self {
        assert_eq!(self.status, status, "body {}", String::from_utf8_lossy(&self.body));
        if !code.is_empty() {
            assert_eq!(self.code(), code);
        }
        self
    }
}

#[derive(Clone)]
pub struct Api {
    pub base: String,
    pub http: reqwest::Client,
}

impl Api {
    pub fn new(base: &str) -> Self {
        Api { base: base.to_string(), http: reqwest::Client::builder().pool_max_idle_per_host(64).build().unwrap() }
    }

    pub async fn raw(
        &self,
        method: &str,
        path: &str,
        token: Option<&str>,
        body: Option<Vec<u8>>,
        content_type: &str,
    ) -> Resp {
        let m = reqwest::Method::from_bytes(method.as_bytes()).unwrap();
        let mut rb = self.http.request(m, format!("{}{}", self.base, path));
        if let Some(t) = token {
            rb = rb.bearer_auth(t);
        }
        if let Some(b) = body {
            rb = rb.header("content-type", content_type).body(b);
        }
        let r = rb.send().await.expect("request failed");
        let status = r.status().as_u16();
        let headers = r.headers().clone();
        Resp { status, headers, body: r.bytes().await.unwrap().to_vec() }
    }

    pub async fn call(&self, method: &str, path: &str, token: Option<&str>, body: Option<Value>) -> Resp {
        self.raw(method, path, token, body.map(|b| serde_json::to_vec(&b).unwrap()), "application/json").await
    }

    pub async fn get(&self, path: &str, token: Option<&str>) -> Resp {
        self.call("GET", path, token, None).await
    }

    pub async fn post(&self, path: &str, token: Option<&str>, body: Value) -> Resp {
        self.call("POST", path, token, Some(body)).await
    }
}

#[derive(Clone, Debug)]
pub struct Dev {
    pub user_id: String,
    pub device_id: String,
    pub token: String,
}

impl Dev {
    pub fn t(&self) -> Option<&str> {
        Some(&self.token)
    }
}

pub struct Account {
    pub aik: SigningKey,
    pub user_id: String,
    pub username: String,
    pub devices: Vec<Dev>,
}

impl Account {
    pub fn d(&self, i: usize) -> &Dev {
        &self.devices[i]
    }
}

pub async fn try_register(api: &Api, invite: &str, username: &str, aik: &SigningKey, device_id: &str) -> Resp {
    let req = RegisterReq {
        invite: invite.to_string(),
        username: username.to_string(),
        display_name: format!("{username} display"),
        cert: cert(aik, device_id, now()),
        key_packages: vec![kp(1, false), kp(2, true)],
    };
    api.post("/v1/register", None, serde_json::to_value(req).unwrap()).await
}

pub async fn register(api: &Api, invite: &str, username: &str) -> Account {
    let aik = new_key();
    let r = try_register(api, invite, username, &aik, &device_id()).await.ok();
    let resp: RegisterResp = r.json();
    Account {
        user_id: resp.user_id.clone(),
        aik,
        username: username.to_string(),
        devices: vec![Dev { user_id: resp.user_id, device_id: resp.device_id, token: resp.token }],
    }
}

pub async fn try_add_device(api: &Api, cert: DeviceCert) -> Resp {
    let req = AddDeviceReq { cert, key_packages: vec![kp(9, true)] };
    api.post("/v1/devices", None, serde_json::to_value(req).unwrap()).await
}

pub async fn add_device(api: &Api, acct: &mut Account) -> Dev {
    let r = try_add_device(api, cert(&acct.aik, &device_id(), now())).await.ok();
    let resp: RegisterResp = r.json();
    let d = Dev { user_id: resp.user_id, device_id: resp.device_id, token: resp.token };
    acct.devices.push(d.clone());
    d
}

pub async fn create_group(api: &Api, dev: &Dev) -> String {
    let g = hex_id();
    api.post("/v1/groups", dev.t(), json!({ "group_id": g })).await.ok();
    g
}

pub fn send_body(group: &str, epoch: u64, kind: &str, payload: &[u8]) -> Value {
    json!({
        "msg_id": hex_id(),
        "group_id": group,
        "epoch": epoch,
        "kind": kind,
        "payload": b64::encode(payload),
    })
}

pub async fn send(api: &Api, dev: &Dev, body: &Value) -> Resp {
    api.post("/v1/send", dev.t(), body.clone()).await
}

pub fn commit_body(group: &str, epoch: u64, add: &[&Dev], remove: &[&Dev]) -> Value {
    let mut b = send_body(group, epoch, "commit", b"commit-bytes");
    b["commit"] = json!({
        "add": add.iter().map(|d| json!({ "device_id": d.device_id, "welcome": b64::encode(format!("welcome-{}", d.device_id).as_bytes()) })).collect::<Vec<_>>(),
        "remove": remove.iter().map(|d| d.device_id.clone()).collect::<Vec<_>>(),
    });
    b
}

/// Creates a group with `owner` and adds `others` in one commit (epoch 0 to 1).
pub async fn group_with(api: &Api, owner: &Dev, others: &[&Dev]) -> String {
    let g = create_group(api, owner).await;
    let r: SendResp = send(api, owner, &commit_body(&g, 0, others, &[])).await.ok().json();
    assert_eq!(r.epoch, 1);
    g
}

pub async fn mailbox(api: &Api, dev: &Dev, after: u64, limit: u32) -> MailboxResp {
    api.get(&format!("/v1/mailbox?after={after}&limit={limit}"), dev.t()).await.ok().json()
}

/// Every stored item for the device (all pages).
pub async fn mailbox_all(api: &Api, dev: &Dev) -> Vec<Envelope> {
    let mut out = Vec::new();
    let mut after = 0;
    loop {
        let page = mailbox(api, dev, after, 500).await;
        if let Some(last) = page.items.last() {
            after = last.seq;
        }
        out.extend(page.items);
        if !page.more {
            return out;
        }
    }
}

pub async fn ack(api: &Api, dev: &Dev, up_to: u64) {
    api.post("/v1/mailbox/ack", dev.t(), json!({ "up_to": up_to })).await.ok();
}

pub fn notice_for(e: &Envelope) -> Notice {
    assert_eq!(e.kind, Kind::Notice);
    serde_json::from_slice(&e.payload).unwrap()
}

// ---------------------------------------------------------------------------
// WebSocket
// ---------------------------------------------------------------------------

pub type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

pub async fn ws_connect(ws_url: &str, token: &str) -> Ws {
    let mut req = ws_url.into_client_request().unwrap();
    req.headers_mut().insert("authorization", format!("Bearer {token}").parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.expect("ws connect");
    match next_frame(&mut ws, Duration::from_secs(5)).await {
        Some(ServerFrame::Hello { protocol, .. }) => assert_eq!(protocol, PROTOCOL_VERSION),
        other => panic!("expected Hello, got {other:?}"),
    }
    ws
}

/// The next server frame, skipping transport pings; None on timeout or close.
pub async fn next_frame(ws: &mut Ws, wait: Duration) -> Option<ServerFrame> {
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next()).await.ok()??;
        match msg.ok()? {
            Message::Text(t) => return Some(serde_json::from_str(t.as_str()).expect("server frame")),
            Message::Close(_) => return None,
            _ => continue,
        }
    }
}

pub async fn next_env(ws: &mut Ws, wait: Duration) -> Option<Envelope> {
    match next_frame(ws, wait).await? {
        ServerFrame::Env { e } => Some(e),
        other => panic!("expected Env, got {other:?}"),
    }
}

pub async fn ws_ping(ws: &mut Ws) {
    ws.send(Message::Text(serde_json::to_string(&ClientFrame::Ping).unwrap().into())).await.unwrap();
}
