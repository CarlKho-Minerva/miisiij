//! Test harness: real engines talking to a real in-process server over real
//! HTTP, with a transport that can lose requests or responses on demand.
#![allow(dead_code)]

use miisiij_core::store::MemStore;
use miisiij_core::transport::{HttpRequest, HttpResponse, Transport, UreqTransport};
use miisiij_core::{Engine, Error};
use miisiij_server::config::RateLimit;
use miisiij_server::{Config, TestServer};
use serde_json::{json, Value};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Fault {
    /// The request never reaches the server.
    LoseRequest,
    /// The server handles the request; the answer never comes back.
    LoseResponse,
}

type Rewrite = Box<dyn Fn(&HttpRequest, &mut HttpResponse) + Send + Sync>;

pub struct Flaky {
    real: UreqTransport,
    /// (path fragment, fault, how many times)
    faults: Mutex<Vec<(String, Fault, u32)>>,
    pub offline: Mutex<bool>,
    pub sent: Mutex<Vec<String>>,
    /// Lets a test play a lying server.
    pub rewrite: Mutex<Option<Rewrite>>,
    /// (from, to): stands in for a reverse proxy after a server restart.
    redirect: Mutex<Option<(String, String)>>,
}

impl Flaky {
    pub fn new() -> Arc<Flaky> {
        Arc::new(Flaky { real: UreqTransport::new(), faults: Mutex::new(Vec::new()), offline: Mutex::new(false), sent: Mutex::new(Vec::new()), rewrite: Mutex::new(None), redirect: Mutex::new(None) })
    }
    pub fn fail(&self, path: &str, fault: Fault, times: u32) {
        self.faults.lock().unwrap().push((path.to_string(), fault, times));
    }
    pub fn set_offline(&self, off: bool) {
        *self.offline.lock().unwrap() = off;
    }
    pub fn redirect(&self, from: &str, to: &str) {
        *self.redirect.lock().unwrap() = Some((from.to_string(), to.to_string()));
    }
    pub fn count(&self, path: &str) -> usize {
        self.sent.lock().unwrap().iter().filter(|p| p.contains(path)).count()
    }
}

impl Transport for Flaky {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse, Error> {
        if *self.offline.lock().unwrap() {
            return Err(Error::Network("offline".into()));
        }
        let fault = {
            let mut faults = self.faults.lock().unwrap();
            let hit = faults.iter_mut().find(|(p, _, n)| *n > 0 && req.url.contains(p.as_str()));
            hit.map(|(_, f, n)| {
                *n -= 1;
                *f
            })
        };
        if fault == Some(Fault::LoseRequest) {
            return Err(Error::Network("request lost".into()));
        }
        self.sent.lock().unwrap().push(format!("{} {}", req.method, req.url));
        let mut routed = req.clone();
        if let Some((from, to)) = self.redirect.lock().unwrap().as_ref() {
            routed.url = routed.url.replacen(from.as_str(), to.as_str(), 1);
        }
        let mut resp = self.real.send(&routed)?;
        if fault == Some(Fault::LoseResponse) {
            return Err(Error::Network("response lost".into()));
        }
        if let Some(f) = self.rewrite.lock().unwrap().as_ref() {
            f(req, &mut resp);
        }
        Ok(resp)
    }
}

pub struct World {
    pub server: Option<TestServer>,
    pub base: String,
    pub clock: Arc<AtomicU64>,
}

fn config(dir: std::path::PathBuf) -> Config {
    let mut c = Config::for_data_dir(dir);
    let open = RateLimit { burst: 1_000_000, per_sec: 1_000_000.0 };
    c.rate_public = open;
    c.rate_device = open;
    c
}

impl World {
    pub fn new() -> World {
        Self::with(|_| {})
    }
    pub fn with(tweak: impl FnOnce(&mut Config)) -> World {
        let dir = std::env::temp_dir().join(format!("miisiij-core-test-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::SeqCst)));
        std::fs::create_dir_all(&dir).unwrap();
        let mut c = config(dir);
        tweak(&mut c);
        let server = TestServer::start_with(c);
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis() as u64;
        World { base: server.base_url.clone(), server: Some(server), clock: Arc::new(AtomicU64::new(now)) }
    }
    pub fn server(&self) -> &TestServer {
        self.server.as_ref().unwrap()
    }
    pub fn data_dir(&self) -> std::path::PathBuf {
        self.server().data_dir.clone()
    }
    /// Stops the server and starts it again on the same data.
    pub fn restart_server(&mut self) {
        let dir = self.data_dir();
        self.server.take().unwrap().stop();
        let server = TestServer::start_with(config(dir));
        self.base = server.base_url.clone();
        self.server = Some(server);
    }
    pub fn advance(&self, ms: u64) {
        self.clock.fetch_add(ms, Ordering::SeqCst);
    }
    pub fn engine(&self, store: MemStore, net: Arc<Flaky>) -> Engine {
        let clock = self.clock.clone();
        Engine::open(Box::new(store), net, Arc::new(move || clock.load(Ordering::SeqCst))).expect("engine opens")
    }
    /// A fresh device with a new account.
    pub fn user(&self, username: &str) -> Client {
        let mut c = self.blank();
        let invite = self.server().invite(1);
        c.ok("account.register", json!({"server": self.base, "invite": invite, "username": username, "display_name": cap(username), "device_name": format!("{username}-phone")}));
        c.user_id = c.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
        c
    }
    /// A fresh device with no account.
    pub fn blank(&self) -> Client {
        let store = MemStore::new();
        let net = Flaky::new();
        Client { engine: self.engine(store.clone(), net.clone()), store, net, user_id: String::new(), events: Vec::new(), auto_flush: true }
    }
}

static NEXT: AtomicU64 = AtomicU64::new(0);

fn cap(s: &str) -> String {
    let mut c = s.chars();
    c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
}

pub struct Client {
    pub engine: Engine,
    pub store: MemStore,
    pub net: Arc<Flaky>,
    pub user_id: String,
    pub events: Vec<Value>,
    /// Flush after every call that leaves network work, as hosts do.
    pub auto_flush: bool,
}

impl Client {
    /// Calls the engine the way a host does and returns the raw answer.
    pub fn call(&mut self, method: &str, args: Value) -> Value {
        let out: Value = serde_json::from_str(&self.engine.call(method, &args.to_string())).unwrap();
        if let Some(ev) = out["events"].as_array() {
            self.events.extend(ev.iter().cloned());
        }
        // What every host does: when a call leaves work for the network,
        // flush once. If the flush itself leaves work, the next tick retries.
        if self.auto_flush && out["pending"] == true && !method.starts_with("sync.") {
            let flushed: Value = serde_json::from_str(&self.engine.call("sync.flush", "{}")).unwrap();
            if let Some(ev) = flushed["events"].as_array() {
                self.events.extend(ev.iter().cloned());
            }
        }
        out
    }
    pub fn ok(&mut self, method: &str, args: Value) -> Value {
        let out = self.call(method, args);
        assert!(out.get("err").is_none(), "{method} failed: {}", out["err"]);
        out["ok"].clone()
    }
    pub fn err(&mut self, method: &str, args: Value) -> String {
        let out = self.call(method, args);
        assert!(out.get("err").is_some(), "{method} should have failed but returned {}", out["ok"]);
        out["err"]["code"].as_str().unwrap().to_string()
    }
    pub fn sync(&mut self) -> u64 {
        self.ok("sync.run", json!({}))["received"].as_u64().unwrap()
    }
    pub fn tick(&mut self) {
        self.ok("sync.tick", json!({}));
    }
    pub fn convs(&mut self) -> Vec<Value> {
        self.ok("conv.list", json!({})).as_array().unwrap().clone()
    }
    pub fn messages(&mut self, conv: &str) -> Vec<Value> {
        self.ok("msg.list", json!({"conv_id": conv, "limit": 100000}))["messages"].as_array().unwrap().clone()
    }
    /// Text messages only, in order.
    pub fn texts(&mut self, conv: &str) -> Vec<String> {
        self.messages(conv).iter().filter(|m| m["kind"] == "text").map(|m| m["text"].as_str().unwrap().to_string()).collect()
    }
    pub fn system_tags(&mut self, conv: &str) -> Vec<String> {
        self.messages(conv).iter().filter(|m| m["kind"] == "system").map(|m| m["system"].as_str().unwrap().to_string()).collect()
    }
    pub fn send(&mut self, conv: &str, text: &str) -> String {
        self.ok("msg.send", json!({"conv_id": conv, "text": text}))["id"].as_str().unwrap().to_string()
    }
    pub fn direct(&mut self, other: &Client) -> String {
        self.ok("conv.create_direct", json!({"user_id": other.user_id}))["conv_id"].as_str().unwrap().to_string()
    }
    pub fn had_event(&self, t: &str) -> bool {
        self.events.iter().any(|e| e["t"] == t)
    }
    pub fn events_of(&self, t: &str) -> Vec<Value> {
        self.events.iter().filter(|e| e["t"] == t).cloned().collect()
    }
    pub fn epoch(&mut self, conv: &str) -> u64 {
        self.ok("conv.devices", json!({"conv_id": conv}))["epoch"].as_u64().unwrap()
    }
    pub fn device_count(&mut self, conv: &str) -> usize {
        self.ok("conv.devices", json!({"conv_id": conv}))["devices"].as_array().unwrap().len()
    }
    /// Throws the engine away and opens a new one on the same store, as an
    /// app restart would.
    pub fn restart(&mut self, world: &World) {
        self.engine = world.engine(self.store.clone(), self.net.clone());
    }
}

/// Syncs every client until nothing more arrives anywhere.
pub fn settle(clients: &mut [&mut Client]) {
    for _ in 0..30 {
        let mut moved = 0;
        for c in clients.iter_mut() {
            moved += c.sync();
        }
        if moved == 0 {
            return;
        }
    }
    panic!("clients did not settle");
}

/// Reads every file under a directory, to look for things that must not be
/// there.
pub fn all_bytes(dir: &std::path::Path) -> Vec<u8> {
    let mut out = Vec::new();
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        for entry in std::fs::read_dir(&d).unwrap().flatten() {
            let p = entry.path();
            if p.is_dir() {
                stack.push(p);
            } else if let Ok(data) = std::fs::read(&p) {
                out.extend_from_slice(&data);
                out.push(0);
            }
        }
    }
    out
}

pub fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}
