//! Measurements, not assertions. Run with:
//!   cargo test -p miisiij-core --release --test perf -- --ignored --nocapture
//! Everything runs on one machine over loopback; the numbers show what the
//! software costs, not what a real network adds.

mod common;
use common::*;
use serde_json::json;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Instant;

fn summary(name: &str, mut ms: Vec<f64>) {
    ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let pick = |q: f64| ms[((ms.len() as f64 - 1.0) * q).round() as usize];
    println!(
        "MEASURE {name}: n={} min={:.2} p50={:.2} p95={:.2} p99={:.2} max={:.2} (ms)",
        ms.len(),
        ms[0],
        pick(0.50),
        pick(0.95),
        pick(0.99),
        ms[ms.len() - 1]
    );
}

#[test]
#[ignore]
fn online_delivery_latency() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);

    // Bob listens on the real WebSocket, as an app does: one lane handles
    // incoming frames, another does the network work (receipts).
    let ws = bob.ok("sync.ws", json!({}));
    let url = format!("{}?token={}", ws["url"].as_str().unwrap(), ws["token"].as_str().unwrap());
    let (mut socket, _) = tungstenite::connect(url).expect("websocket connects");
    let arrived: Arc<Mutex<HashMap<String, Instant>>> = Arc::default();
    let bob = Arc::new(bob);
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let (bob2, arrived2) = (bob.clone(), arrived.clone());
    let reader = std::thread::spawn(move || loop {
        let Ok(msg) = socket.read() else { break };
        let tungstenite::Message::Text(text) = msg else { continue };
        let out: serde_json::Value = serde_json::from_str(&bob2.engine.call("sync.push", &json!({"frame": text.to_string()}).to_string())).unwrap();
        let now = Instant::now();
        let mut seen = arrived2.lock().unwrap();
        for ev in out["events"].as_array().unwrap() {
            if ev["t"] == "msg_added" {
                seen.entry(ev["id"].as_str().unwrap().to_string()).or_insert(now);
            }
        }
        if seen.len() >= 500 {
            break;
        }
    });
    let (bob3, done3) = (bob.clone(), done.clone());
    let network_lane = std::thread::spawn(move || {
        while !done3.load(std::sync::atomic::Ordering::SeqCst) {
            bob3.engine.call("sync.flush", "{}");
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    });

    alice.auto_flush = false;
    let mut sent: HashMap<String, Instant> = HashMap::new();
    let (mut shown, mut accepted) = (Vec::new(), Vec::new());
    for i in 0..500 {
        let t0 = Instant::now();
        let id = alice.send(&conv, &format!("m{i}"));
        shown.push(t0.elapsed().as_secs_f64() * 1000.0);
        alice.ok("sync.flush", json!({}));
        accepted.push(t0.elapsed().as_secs_f64() * 1000.0);
        sent.insert(id, t0);
        std::thread::sleep(std::time::Duration::from_millis(4));
    }
    reader.join().unwrap();
    done.store(true, std::sync::atomic::Ordering::SeqCst);
    network_lane.join().unwrap();
    let arrived = arrived.lock().unwrap();
    assert_eq!(arrived.len(), 500, "every message must arrive");
    let end_to_end: Vec<f64> = sent.iter().map(|(k, t0)| arrived[k].duration_since(*t0).as_secs_f64() * 1000.0).collect();
    summary("message shown on the sender's own screen", shown);
    summary("server has durably accepted it", accepted);
    summary("decrypted and saved on the other device", end_to_end);
    // Receipts came back batched, not one request per message.
    let receipts = bob.net.count("/v1/send");
    println!("MEASURE receipts: {receipts} requests acknowledged 500 messages");
}

#[test]
#[ignore]
fn group_fanout_and_catch_up() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut others: Vec<Client> = (0..7).map(|i| w.user(&format!("member{i}"))).collect();
    let ids: Vec<String> = others.iter().map(|c| c.user_id.clone()).collect();
    let t0 = Instant::now();
    let g = alice.ok("conv.create_group", json!({"title": "Eight", "user_ids": ids}))["conv_id"].as_str().unwrap().to_string();
    println!("MEASURE create an 8-person group: {:.1} ms", t0.elapsed().as_secs_f64() * 1000.0);
    for c in others.iter_mut() {
        c.sync();
    }
    let mut send = Vec::new();
    for i in 0..200 {
        let t = Instant::now();
        alice.send(&g, &format!("g{i}"));
        send.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    summary("send to an 8-person group", send);
    let t = Instant::now();
    let got = others[0].sync();
    println!("MEASURE one device catches up on {got} queued envelopes: {:.1} ms", t.elapsed().as_secs_f64() * 1000.0);
    assert_eq!(others[0].texts(&g).len(), 200);
}
