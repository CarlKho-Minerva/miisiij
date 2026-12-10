//! Sample family for design and store screenshots, against a LOCAL development server only.
//!
//!   cargo run -p miisiij-demo --example screens_seed -- <server> <invitation code> <phone username>
//!
//! Registers four accounts (Mama, Papa, Lola, Tito Ben) in memory, waits for the phone's account
//! to exist, then writes to it: one direct message from each, and a "Family" group with all five.
//! The phone answers through its Debug-only script hook (clients/ios App/DebugScript.swift); this
//! program waits for each of those answers before the next line, so the conversation reads in order.
//! Everything is real: real accounts, real MLS, real messages, on the server you name. Refuses any
//! server that is not on this computer.

use miisiij_core::store::MemStore;
use miisiij_core::transport::UreqTransport;
use miisiij_core::Engine;
use serde_json::{json, Value};
use std::sync::Arc;
use std::thread::sleep;
use std::time::{Duration, Instant};

struct Bot {
    name: &'static str,
    engine: Engine,
    user_id: String,
}

impl Bot {
    fn call(&self, method: &str, args: Value) -> Result<Value, String> {
        let out: Value = serde_json::from_str(&self.engine.call(method, &args.to_string())).map_err(|e| e.to_string())?;
        match out.get("err") {
            Some(e) => Err(format!("{} {method}: {}", self.name, e["message"].as_str().unwrap_or("?"))),
            None => Ok(out["ok"].clone()),
        }
    }

    fn ok(&self, method: &str, args: Value) -> Value {
        self.call(method, args).unwrap_or_else(|e| panic!("{e}"))
    }

    fn sync(&self) {
        let _ = self.call("sync.run", json!({}));
        let _ = self.call("sync.flush", json!({}));
    }

    fn say(&self, conv: &str, text: &str) {
        self.ok("msg.send", json!({"conv_id": conv, "text": text}));
        for _ in 0..5 {
            self.sync();
            let pending = self.ok("msg.list", json!({"conv_id": conv, "limit": 5}))["messages"]
                .as_array()
                .map(|m| m.iter().any(|x| x["state"] == "sending"))
                .unwrap_or(false);
            if !pending {
                break;
            }
            sleep(Duration::from_millis(400));
        }
        println!("{}: {text}", self.name);
        sleep(Duration::from_millis(1500));
    }

    /// Waits until a message containing `needle` is in `conv`.
    fn wait_for(&self, conv: &str, needle: &str, everyone: &[&Bot]) {
        let start = Instant::now();
        loop {
            for bot in everyone {
                bot.sync();
            }
            let found = self.ok("msg.list", json!({"conv_id": conv, "limit": 60}))["messages"]
                .as_array()
                .map(|m| m.iter().any(|x| x["text"].as_str().unwrap_or("").contains(needle)))
                .unwrap_or(false);
            if found {
                return;
            }
            if start.elapsed() > Duration::from_secs(300) {
                panic!("{} never saw \"{needle}\"; is the phone running its script?", self.name);
            }
            sleep(Duration::from_secs(1));
        }
    }

    /// Waits until this account is in the conversation (a group's welcome has arrived).
    fn wait_for_conv(&self, conv: &str) {
        let start = Instant::now();
        while self.call("conv.get", json!({"conv_id": conv})).is_err() {
            self.sync();
            if start.elapsed() > Duration::from_secs(120) {
                panic!("{} never joined the group", self.name);
            }
            sleep(Duration::from_millis(700));
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [server, invite, phone] = &args[..] else {
        eprintln!("usage: screens_seed <server> <invitation code> <phone username>");
        std::process::exit(2);
    };
    let host = server.trim_start_matches("http://").split(['/', ':']).next().unwrap_or("");
    if !(host == "127.0.0.1" || host == "localhost") {
        eprintln!("screens_seed only talks to a development server on this computer, not {server}");
        std::process::exit(2);
    }
    let tag = std::env::var("SEED_TAG").unwrap_or_default();
    let people: [(&str, &'static str); 4] = [("mama", "Mama"), ("papa", "Papa"), ("lola", "Lola"), ("titoben", "Tito Ben")];
    let bots: Vec<Bot> = people
        .iter()
        .map(|(username, name)| {
            let engine = Engine::open(Box::new(MemStore::new()), Arc::new(UreqTransport::new()), miisiij_core::system_clock())
                .expect("engine opens");
            let mut bot = Bot { name, engine, user_id: String::new() };
            bot.ok("account.register", json!({"server": server, "invite": invite, "username": format!("{username}{tag}"),
                                              "display_name": name, "device_name": "sample"}));
            bot.user_id = bot.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
            println!("registered {name}");
            bot
        })
        .collect();
    let (mama, papa, lola, ben) = (&bots[0], &bots[1], &bots[2], &bots[3]);
    let all: Vec<&Bot> = bots.iter().collect();

    println!("waiting for the phone's account {phone}");
    let me = loop {
        if let Ok(found) = mama.call("users.lookup", json!({"username": phone})) {
            break found["user_id"].as_str().unwrap().to_string();
        }
        sleep(Duration::from_secs(2));
    };

    // Direct conversations, oldest first, so the list reads Family, Lola, Tito Ben, Papa, Mama.
    let direct = |bot: &Bot| -> String {
        bot.ok("users.lookup", json!({"username": phone}));
        bot.ok("conv.create_direct", json!({"user_id": me}))["conv_id"].as_str().unwrap().to_string()
    };
    let mama_dm = direct(mama);
    mama.say(&mama_dm, "Did you get the photos from the party?");
    let papa_dm = direct(papa);
    papa.say(&papa_dm, "The car is fixed. I can drive Lola on Sunday.");
    let ben_dm = direct(ben);
    ben.say(&ben_dm, "Are we still on for basketball on Saturday?");
    let lola_dm = direct(lola);
    lola.say(&lola_dm, "Did you eat already, anak?");
    lola.wait_for(&lola_dm, "Yes, Lola", &all);
    lola.say(&lola_dm, "Good. Call me when you are home, anak.");

    // The family group.
    for bot in [papa, lola, ben] {
        mama.ok("users.lookup", json!({"username": bot.ok("account.get", json!({}))["username"]}));
    }
    let family = mama.ok("conv.create_group", json!({"title": "Family", "user_ids": [me, papa.user_id, lola.user_id, ben.user_id]}))["conv_id"]
        .as_str()
        .unwrap()
        .to_string();
    mama.sync();
    for bot in [papa, lola, ben] {
        bot.wait_for_conv(&family);
    }
    mama.say(&family, "Sunday lunch at our house. I am making adobo.");
    mama.wait_for(&family, "I will be there by noon", &all);
    mama.say(&family, "Just bring yourself, and a jacket. It gets cold in the evening.");
    papa.say(&family, "I will pick up the leche flan on the way.");
    ben.say(&family, "Count us in. The kids cannot wait.");
    lola.wait_for(&family, "See you all on Sunday", &all);
    lola.say(&family, "Save me a plate of adobo. I will bring the pancit.");

    println!("seeded; keeping the accounts online for receipts (Ctrl-C to stop)");
    let until = Instant::now() + Duration::from_secs(
        std::env::var("SEED_STAY_SECONDS").ok().and_then(|v| v.parse().ok()).unwrap_or(1800),
    );
    while Instant::now() < until {
        for bot in &all {
            bot.sync();
            let _ = bot.call("sync.tick", json!({}));
        }
        sleep(Duration::from_secs(2));
    }
}
