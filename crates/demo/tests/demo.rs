//! The demo account, run as the real binary against a real server, talked
//! to by a real client engine.

use miisiij_core::store::MemStore;
use miisiij_core::transport::UreqTransport;
use miisiij_core::Engine;
use serde_json::{json, Value};
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

fn call(e: &Engine, method: &str, args: Value) -> Value {
    let out: Value = serde_json::from_str(&e.call(method, &args.to_string())).unwrap();
    if out["pending"] == true && !method.starts_with("sync.") {
        e.call("sync.flush", "{}");
    }
    assert!(out.get("err").is_none(), "{method} failed: {}", out["err"]);
    out["ok"].clone()
}

fn texts(e: &Engine, conv: &str) -> Vec<(bool, String)> {
    call(e, "msg.list", json!({"conv_id": conv, "limit": 100}))["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["kind"] == "text")
        .map(|m| (m["mine"] == true, m["text"].as_str().unwrap().to_string()))
        .collect()
}

fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
    let t0 = Instant::now();
    while t0.elapsed() < Duration::from_secs(25) {
        if ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(300));
    }
    panic!("timed out waiting for {what}");
}

#[test]
fn the_demo_account_greets_answers_and_declines_calls() {
    let dir = std::env::temp_dir().join(format!("miisiij-demo-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = miisiij_server::Config::for_data_dir(dir.join("server"));
    config.livekit = Some(miisiij_server::config::LiveKitConfig { url: "ws://127.0.0.1:7880".into(), api_key: "devkey".into(), api_secret: "0123456789abcdef0123456789abcdef".into() }); // gitleaks:allow (local test key)
    let server = miisiij_server::TestServer::start_with(config);

    let demo_env = |c: &mut Command| {
        c.env("MIISIIJ_DEMO_DIR", dir.join("demo")).env("MIISIIJ_DEMO_SERVER", &server.base_url).env("MIISIIJ_PUBLIC_URL", "https://chat.example.org");
    };
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_miisiij-demo"));
    demo_env(&mut cmd);
    let mut bot = cmd.arg("serve").env("MIISIIJ_DEMO_INVITE", server.invite(1)).stderr(Stdio::null()).spawn().unwrap();

    // Ask the running account for an invitation link, as an operator would.
    let mut link = String::new();
    wait_for("an invitation link from the demo account", || {
        let mut c = Command::new(env!("CARGO_BIN_EXE_miisiij-demo"));
        demo_env(&mut c);
        let out = c.args(["invite", "--uses", "3", "--days", "2"]).output().unwrap();
        link = String::from_utf8_lossy(&out.stdout).trim().to_string();
        out.status.success() && link.contains("/i/")
    });
    assert!(link.starts_with("https://chat.example.org/i/"), "the link must carry the public address: {link}");
    let (path, inviter) = link.split_once('#').unwrap();
    let code = path.rsplit('/').next().unwrap();

    // A new person with one device joins from that link.
    let me = Engine::open(Box::new(MemStore::new()), Arc::new(UreqTransport::new()), miisiij_core::system_clock()).unwrap();
    call(&me, "account.register", json!({"server": server.base_url, "invite": code, "username": "reviewer", "display_name": "Reviewer", "device_name": "ipad"}));
    let conv = call(&me, "invite.join", json!({"inviter": inviter}))["conv_id"].as_str().unwrap().to_string();

    // The demo account greets first, and says what it is.
    wait_for("the greeting", || {
        call(&me, "sync.run", json!({}));
        texts(&me, &conv).iter().any(|(mine, t)| !mine && t.contains("demo account") && t.contains("can read what you send"))
    });
    // It answers a message.
    call(&me, "msg.send", json!({"conv_id": conv, "text": "kumusta"}));
    wait_for("an answer", || {
        call(&me, "sync.run", json!({}));
        texts(&me, &conv).iter().any(|(mine, t)| !mine && t.contains("You wrote: \"kumusta\""))
    });
    // My message shows as read by it.
    let mine = call(&me, "msg.list", json!({"conv_id": conv}))["messages"].as_array().unwrap().iter().find(|m| m["text"] == "kumusta").cloned().unwrap();
    assert_eq!(mine["read_by"].as_array().unwrap().len(), 1);
    // It cannot take a call, and says so instead of leaving it ringing.
    let started = call(&me, "call.start", json!({"conv_id": conv}));
    wait_for("the call to be declined", || {
        call(&me, "sync.run", json!({}));
        call(&me, "call.get", json!({"call_id": started["call_id"]}))["phase"] == "ended" && texts(&me, &conv).iter().any(|(mine, t)| !mine && t.contains("cannot pick up calls"))
    });
    // The greeting was sent once.
    assert_eq!(texts(&me, &conv).iter().filter(|(_, t)| t.contains("I am the Miisiij demo account")).count(), 1);

    bot.kill().unwrap();
    let _ = bot.wait();
    server.stop();
    let _ = std::fs::remove_dir_all(&dir);
}
