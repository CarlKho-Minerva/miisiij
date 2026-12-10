//! Send-to-receive latency on localhost.
//!
//! `cargo run --release -p miisiij-server --example bench_send [N]`
//!
//! Two devices share a group. The sender posts N (default 2000) app messages
//! one after another over HTTP; the receiver holds a WebSocket. Latency is
//! the time from just before the HTTP request is sent to the moment the
//! envelope arrives on the receiver's socket. Every send is stored durably
//! (SQLite WAL, synchronous=FULL) before it is acknowledged.

use ed25519_dalek::{Signer, SigningKey};
use futures_util::StreamExt;
use miisiij_proto::identity::user_id_from_aik;
use miisiij_proto::{b64, DeviceCert, RegisterResp, ServerFrame};
use miisiij_server::config::RateLimit;
use miisiij_server::{Config, TestServer};
use rand::RngCore;
use serde_json::json;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio_tungstenite::tungstenite::Message;

fn rand_bytes(n: usize) -> Vec<u8> {
    let mut v = vec![0u8; n];
    rand::rngs::OsRng.fill_bytes(&mut v);
    v
}

async fn register(http: &reqwest::Client, base: &str, invite: &str, name: &str) -> RegisterResp {
    let aik = SigningKey::from_bytes(&rand_bytes(32).try_into().unwrap());
    let aik_pub = aik.verifying_key().to_bytes().to_vec();
    let mut cert = DeviceCert {
        user_id: user_id_from_aik(&aik_pub),
        device_id: format!("d{}", hex::encode(rand_bytes(16))),
        aik_pub,
        sig_pub: rand_bytes(32),
        created_at: SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs(),
        aik_sig: vec![],
    };
    cert.aik_sig = aik.sign(&cert.signing_input()).to_bytes().to_vec();
    let body = json!({ "invite": invite, "username": name, "display_name": name, "cert": cert, "key_packages": [] });
    http.post(format!("{base}/v1/register")).json(&body).send().await.unwrap().error_for_status().unwrap().json().await.unwrap()
}

fn pct(sorted: &[Duration], p: f64) -> f64 {
    let i = ((p / 100.0) * (sorted.len() - 1) as f64).round() as usize;
    sorted[i].as_secs_f64() * 1000.0
}

#[tokio::main]
async fn main() {
    let n: usize = std::env::args().nth(1).and_then(|a| a.parse().ok()).unwrap_or(2000);
    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.rate_device = RateLimit { burst: 1_000_000, per_sec: 1_000_000.0 };
    let server = TestServer::start_with(cfg);
    let base = server.base_url.clone();
    let http = reqwest::Client::new();
    let invite = server.invite(2);
    let a = register(&http, &base, &invite, "bench_sender").await;
    let b = register(&http, &base, &invite, "bench_receiver").await;
    let group = hex::encode(rand_bytes(16));
    http.post(format!("{base}/v1/groups")).bearer_auth(&a.token).json(&json!({ "group_id": group })).send().await.unwrap().error_for_status().unwrap();
    let commit = json!({
        "msg_id": "commit0", "group_id": group, "epoch": 0, "kind": "commit", "payload": b64::encode(b"c"),
        "commit": { "add": [{ "device_id": b.device_id, "welcome": b64::encode(b"w") }] }
    });
    http.post(format!("{base}/v1/send")).bearer_auth(&a.token).json(&commit).send().await.unwrap().error_for_status().unwrap();

    let mut req = tokio_tungstenite::tungstenite::client::IntoClientRequest::into_client_request(server.ws_url()).unwrap();
    req.headers_mut().insert("authorization", format!("Bearer {}", b.token).parse().unwrap());
    let (mut ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<(usize, Instant)>();
    let reader = tokio::spawn(async move {
        let mut got = 0;
        while let Some(Ok(msg)) = ws.next().await {
            if let Message::Text(t) = msg {
                if let Ok(ServerFrame::Env { e }) = serde_json::from_str::<ServerFrame>(t.as_str()) {
                    let idx = u32::from_be_bytes(e.payload[..4].try_into().unwrap()) as usize;
                    tx.send((idx, Instant::now())).unwrap();
                    got += 1;
                    if got == n {
                        return;
                    }
                }
            }
        }
    });
    tokio::time::sleep(Duration::from_millis(100)).await;

    let mut sent_at = vec![Instant::now(); n];
    let started = Instant::now();
    for (i, slot) in sent_at.iter_mut().enumerate() {
        let mut payload = (i as u32).to_be_bytes().to_vec();
        payload.extend(rand_bytes(252));
        let body = json!({ "msg_id": format!("m{i}"), "group_id": group, "epoch": 1, "kind": "app", "payload": b64::encode(&payload) });
        *slot = Instant::now();
        http.post(format!("{base}/v1/send")).bearer_auth(&a.token).json(&body).send().await.unwrap().error_for_status().unwrap();
    }
    let send_elapsed = started.elapsed();
    tokio::time::timeout(Duration::from_secs(60), reader).await.expect("all frames arrive").unwrap();
    let mut lat = Vec::with_capacity(n);
    while let Ok((i, at)) = rx.try_recv() {
        lat.push(at - sent_at[i]);
    }
    assert_eq!(lat.len(), n, "every message arrived exactly once");
    lat.sort();
    println!("messages        {n} (256-byte payloads, sequential sends, durable writes)");
    println!("send throughput {:.0} msg/s", n as f64 / send_elapsed.as_secs_f64());
    println!(
        "latency ms      p50 {:.2}  p95 {:.2}  p99 {:.2}  max {:.2}",
        pct(&lat, 50.0),
        pct(&lat, 95.0),
        pct(&lat, 99.0),
        lat.last().unwrap().as_secs_f64() * 1000.0
    );
    server.stop();
}
