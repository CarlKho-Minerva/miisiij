//! The demo account.
//!
//! A normal Miisiij account, run by the server's owner next to the server,
//! that answers direct messages by itself. It exists so that a person who
//! has only one device (a new user, or an App Store reviewer) can see a
//! real, end-to-end encrypted conversation work. It uses the same engine as
//! every app. It is a participant in its conversations, so it can read what
//! it is sent, and it says so in its first message.
//!
//!   miisiij-demo serve                       run (the default)
//!   miisiij-demo invite [--uses N] [--days D]  ask the running account for an invitation link
//!
//! Settings (environment): MIISIIJ_DEMO_DIR (default $MIISIIJ_DATA_DIR/demo),
//! MIISIIJ_DEMO_SERVER (default http://127.0.0.1:7480), MIISIIJ_PUBLIC_URL
//! (used in the links it prints), MIISIIJ_DEMO_INVITE (an invitation code,
//! needed only the first time), MIISIIJ_DEMO_USERNAME, MIISIIJ_DEMO_NAME.

use miisiij_core::store::{FileLog, LogStore};
use miisiij_core::transport::UreqTransport;
use miisiij_core::Engine;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

const GREETING: &str = "Hello. I am the Miisiij demo account. I answer by myself, so you can try a conversation with one device. I am run by this server's owner and I can read what you send me, like anyone you write to, so do not send me anything private.";
const NO_CALLS: &str = "I am an automatic account, so I cannot pick up calls. To try a call, invite a second person or use a second device.";

fn env(name: &str, default: &str) -> String {
    std::env::var(name).ok().filter(|v| !v.is_empty()).unwrap_or_else(|| default.to_string())
}

fn dir() -> PathBuf {
    match std::env::var("MIISIIJ_DEMO_DIR") {
        Ok(d) if !d.is_empty() => PathBuf::from(d),
        _ => Path::new(&env("MIISIIJ_DATA_DIR", "./data")).join("demo"),
    }
}

fn storage_key(dir: &Path) -> Result<[u8; 32], String> {
    let path = dir.join("key");
    if let Ok(bytes) = std::fs::read(&path) {
        return bytes.try_into().map_err(|_| "the demo account's key file is damaged".to_string());
    }
    let mut key = [0u8; 32];
    getrandom::getrandom(&mut key).map_err(|e| e.to_string())?;
    std::fs::write(&path, key).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(key)
}

struct Bot {
    engine: Engine,
    events: Vec<Value>,
    /// conversation -> recent reply times, so two automatic accounts can
    /// never talk each other into a loop
    recent: HashMap<String, Vec<Instant>>,
}

impl Bot {
    fn call(&mut self, method: &str, args: Value) -> Result<Value, String> {
        let out: Value = serde_json::from_str(&self.engine.call(method, &args.to_string())).map_err(|e| e.to_string())?;
        if let Some(ev) = out["events"].as_array() {
            self.events.extend(ev.iter().cloned());
        }
        match out.get("err") {
            Some(e) => Err(format!("{}: {}", e["code"].as_str().unwrap_or("?"), e["message"].as_str().unwrap_or("?"))),
            None => Ok(out["ok"].clone()),
        }
    }

    fn may_reply(&mut self, conv: &str) -> bool {
        let now = Instant::now();
        let list = self.recent.entry(conv.to_string()).or_default();
        list.retain(|t| now.duration_since(*t) < Duration::from_secs(60));
        if list.len() >= 12 {
            return false;
        }
        list.push(now);
        true
    }

    fn say(&mut self, conv: &str, text: &str) {
        if self.may_reply(conv) {
            let _ = self.call("msg.send", json!({"conv_id": conv, "text": text}));
        }
    }

    fn is_direct(&mut self, conv: &str) -> bool {
        self.call("conv.get", json!({"conv_id": conv})).map(|c| c["kind"] == "direct" && c["left"] != true).unwrap_or(false)
    }

    fn handle(&mut self, ev: &Value) {
        match ev["t"].as_str() {
            Some("conv_updated") => {
                let Some(conv) = ev["conv_id"].as_str().map(str::to_string) else { return };
                if !self.is_direct(&conv) {
                    return;
                }
                // Greet once: when nothing has been said by this account yet.
                let said_something = self
                    .call("msg.list", json!({"conv_id": conv, "limit": 200}))
                    .map(|l| l["messages"].as_array().map(|m| m.iter().any(|x| x["mine"] == true)).unwrap_or(false))
                    .unwrap_or(true);
                if !said_something {
                    self.say(&conv, GREETING);
                }
            }
            Some("msg_added") => {
                let (Some(conv), Some(id)) = (ev["conv_id"].as_str().map(str::to_string), ev["id"].as_str().map(str::to_string)) else { return };
                let Ok(msg) = self.call("msg.get", json!({"conv_id": conv, "id": id})) else { return };
                if msg["kind"] != "text" || msg["mine"] == true || !self.is_direct(&conv) {
                    return;
                }
                let _ = self.call("conv.mark_read", json!({"conv_id": conv}));
                let text = msg["text"].as_str().unwrap_or("");
                let attachments = msg["attachments"].as_array().map(|a| a.len()).unwrap_or(0);
                let reply = if attachments > 0 && msg["attachments"][0]["voice"] == true {
                    "I got your voice message. It arrived encrypted and was opened only here.".to_string()
                } else if attachments > 0 {
                    "I got your file. It arrived encrypted and was opened only here.".to_string()
                } else {
                    let short: String = text.chars().take(300).collect();
                    format!("You wrote: \"{short}\". That message was encrypted on your device and opened only on this one.")
                };
                self.say(&conv, &reply);
            }
            Some("call_incoming") => {
                let call = &ev["call"];
                let (Some(call_id), Some(conv)) = (call["call_id"].as_str().map(str::to_string), call["conv_id"].as_str().map(str::to_string)) else { return };
                let _ = self.call("call.end", json!({"call_id": call_id, "connected": false}));
                if self.is_direct(&conv) {
                    self.say(&conv, NO_CALLS);
                }
            }
            _ => {}
        }
    }

    /// Answers a request left by `miisiij-demo invite`.
    fn serve_invite_request(&mut self, dir: &Path) {
        let request = dir.join("invite.request");
        let Ok(body) = std::fs::read_to_string(&request) else { return };
        let _ = std::fs::remove_file(&request);
        let args: Value = serde_json::from_str(&body).unwrap_or(json!({}));
        let answer = match self.call("invite.create", json!({"max_uses": args["uses"].as_u64().unwrap_or(1), "days": args["days"].as_u64().unwrap_or(7)})) {
            Ok(made) => {
                let url = made["url"].as_str().unwrap_or("").to_string();
                // The account talks to the server on loopback; the link must
                // carry the public address.
                let public = env("MIISIIJ_PUBLIC_URL", "");
                let local = env("MIISIIJ_DEMO_SERVER", "http://127.0.0.1:7480");
                let url = if public.is_empty() { url } else { url.replacen(local.trim_end_matches('/'), public.trim_end_matches('/'), 1) };
                json!({"url": url, "code": made["code"]})
            }
            Err(e) => json!({"error": e}),
        };
        let _ = std::fs::write(dir.join("invite.answer"), answer.to_string());
    }
}

fn serve() -> Result<(), String> {
    let dir = dir();
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let key = storage_key(&dir)?;
    let engine = Engine::open(Box::new(LogStore::new(FileLog::new(dir.join("store")), key)), Arc::new(UreqTransport::new()), miisiij_core::system_clock()).map_err(|e| e.to_string())?;
    let mut bot = Bot { engine, events: Vec::new(), recent: HashMap::new() };
    if bot.call("account.get", json!({}))?.is_null() {
        let invite = std::env::var("MIISIIJ_DEMO_INVITE").map_err(|_| "first start needs MIISIIJ_DEMO_INVITE (an invitation code)".to_string())?;
        bot.call(
            "account.register",
            json!({
                "server": env("MIISIIJ_DEMO_SERVER", "http://127.0.0.1:7480"),
                "invite": invite.trim(),
                "username": env("MIISIIJ_DEMO_USERNAME", "miisiij_demo"),
                "display_name": env("MIISIIJ_DEMO_NAME", "Miisiij Demo"),
                "device_name": "server",
            }),
        )?;
        eprintln!("demo account registered");
    }
    eprintln!("demo account running");
    let mut last_tick = Instant::now() - Duration::from_secs(60);
    loop {
        if let Err(e) = bot.call("sync.run", json!({})) {
            if e.starts_with("unauthorized") {
                return Err("the demo account was signed out by the server".into());
            }
        }
        if last_tick.elapsed() >= Duration::from_secs(5) {
            let _ = bot.call("sync.tick", json!({}));
            last_tick = Instant::now();
        }
        // Handling an event can produce more events; drain until quiet.
        for _ in 0..8 {
            let batch = std::mem::take(&mut bot.events);
            if batch.is_empty() {
                break;
            }
            for ev in &batch {
                bot.handle(ev);
            }
            let _ = bot.call("sync.flush", json!({}));
        }
        bot.serve_invite_request(&dir);
        std::thread::sleep(Duration::from_millis(1500));
    }
}

fn invite(args: &[String]) -> Result<(), String> {
    let get = |flag: &str, default: u64| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).and_then(|v| v.parse().ok()).unwrap_or(default);
    let dir = dir();
    let answer = dir.join("invite.answer");
    let _ = std::fs::remove_file(&answer);
    std::fs::write(dir.join("invite.request"), json!({"uses": get("--uses", 1), "days": get("--days", 7)}).to_string()).map_err(|e| e.to_string())?;
    for _ in 0..40 {
        std::thread::sleep(Duration::from_millis(500));
        if let Ok(body) = std::fs::read_to_string(&answer) {
            let _ = std::fs::remove_file(&answer);
            let v: Value = serde_json::from_str(&body).map_err(|e| e.to_string())?;
            return match v["url"].as_str() {
                Some(url) => {
                    println!("{url}");
                    Ok(())
                }
                None => Err(v["error"].as_str().unwrap_or("the demo account could not make an invitation").to_string()),
            };
        }
    }
    Err("the demo account did not answer; is it running?".into())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let result = match args.first().map(String::as_str) {
        Some("invite") => invite(&args[1..]),
        None | Some("serve") => serve(),
        Some(other) => Err(format!("unknown command `{other}`")),
    };
    if let Err(e) = result {
        eprintln!("miisiij-demo: {e}");
        std::process::exit(1);
    }
}
