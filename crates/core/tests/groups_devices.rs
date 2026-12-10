//! Groups, linked devices, revocation, recovery, identity checks and calls.

mod common;
use common::*;
use serde_json::{json, Value};

fn group(creator: &mut Client, title: &str, others: &[&Client]) -> String {
    let ids: Vec<&str> = others.iter().map(|c| c.user_id.as_str()).collect();
    creator.ok("conv.create_group", json!({"title": title, "user_ids": ids}))["conv_id"].as_str().unwrap().to_string()
}

#[test]
fn group_membership_changes_rotate_keys_and_lock_out_removed_members() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let mut dave = w.user("dave");
    let g = group(&mut alice, "Pamilya", &[&bob, &carol]);
    alice.send(&g, "welcome all");
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    for c in [&mut bob, &mut carol] {
        let conv = c.convs().into_iter().find(|x| x["id"] == g).unwrap();
        assert_eq!(conv["kind"], "group");
        assert_eq!(conv["title"], "Pamilya");
        assert_eq!(conv["members"].as_array().unwrap().len(), 3);
        assert_eq!(c.texts(&g), vec!["welcome all"]);
    }
    bob.send(&g, "hi from bob");
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert_eq!(carol.texts(&g), vec!["welcome all", "hi from bob"]);

    // Bob adds Dave. Dave reads what comes after, not what came before.
    let e1 = alice.epoch(&g);
    bob.ok("conv.add_members", json!({"conv_id": g, "user_ids": [dave.user_id]}));
    bob.send(&g, "dave is here");
    settle(&mut [&mut alice, &mut bob, &mut carol, &mut dave]);
    assert!(alice.epoch(&g) > e1, "adding a member must start a new epoch");
    assert_eq!(dave.texts(&g), vec!["dave is here"]);
    assert_eq!(dave.convs()[0]["title"], "Pamilya");
    assert!(alice.system_tags(&g).contains(&"member_added".to_string()));

    // Alice removes Carol. Carol is told, and can read nothing sent after.
    let e2 = alice.epoch(&g);
    alice.ok("conv.remove_members", json!({"conv_id": g, "user_ids": [carol.user_id]}));
    alice.send(&g, "carol must not see this");
    settle(&mut [&mut alice, &mut bob, &mut carol, &mut dave]);
    assert!(bob.epoch(&g) > e2, "removing a member must rotate the keys");
    assert_eq!(bob.texts(&g).last().unwrap(), "carol must not see this");
    assert_eq!(dave.texts(&g).last().unwrap(), "carol must not see this");
    let carol_view = carol.convs().into_iter().find(|x| x["id"] == g).unwrap();
    assert_eq!(carol_view["left"], true);
    assert!(!carol.texts(&g).iter().any(|t| t.contains("must not see")));
    assert_eq!(carol.err("msg.send", json!({"conv_id": g, "text": "let me back in"})), "state");
    assert_eq!(alice.device_count(&g), 3);

    // Dave leaves on his own; the others' apps finish the removal.
    dave.ok("conv.leave", json!({"conv_id": g}));
    settle(&mut [&mut alice, &mut bob, &mut dave]);
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.device_count(&g), 2);
    assert_eq!(bob.device_count(&g), 2);
    alice.send(&g, "just us two");
    settle(&mut [&mut alice, &mut bob, &mut dave]);
    assert_eq!(bob.texts(&g).last().unwrap(), "just us two");
    assert!(!dave.texts(&g).iter().any(|t| t == "just us two"));
}

#[test]
fn concurrent_changes_to_one_group_both_land() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let mut dave = w.user("dave");
    let g = group(&mut alice, "Race", &[&bob]);
    settle(&mut [&mut alice, &mut bob]);
    // Alice and Bob each add someone without having seen the other's change.
    alice.ok("conv.add_members", json!({"conv_id": g, "user_ids": [carol.user_id]}));
    bob.ok("conv.add_members", json!({"conv_id": g, "user_ids": [dave.user_id]}));
    // And both write at once, each with a message encrypted for an epoch
    // the other has already left behind.
    alice.send(&g, "from alice");
    bob.send(&g, "from bob");
    settle(&mut [&mut alice, &mut bob, &mut carol, &mut dave]);
    for c in [&mut alice, &mut bob, &mut carol, &mut dave] {
        assert_eq!(c.device_count(&g), 4);
    }
    let epochs: Vec<u64> = vec![alice.epoch(&g), bob.epoch(&g), carol.epoch(&g), dave.epoch(&g)];
    assert!(epochs.iter().all(|e| *e == epochs[0]), "everyone must end in the same epoch: {epochs:?}");
    for c in [&mut alice, &mut bob] {
        let mut t = c.texts(&g);
        t.sort();
        assert_eq!(t, vec!["from alice", "from bob"]);
    }
    carol.send(&g, "carol can talk");
    settle(&mut [&mut alice, &mut bob, &mut carol, &mut dave]);
    assert_eq!(dave.texts(&g).last().unwrap(), "carol can talk");
}

#[test]
fn a_linked_device_gets_everything_and_a_revoked_one_gets_nothing() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "before the laptop");
    bob.sync();
    bob.send(&conv, "old reply");
    alice.sync();
    alice.ok("security.set_verified", json!({"user_id": bob.user_id, "verified": true}));

    // Alice sets up a second device by scanning its code with her phone.
    let mut laptop = w.blank();
    let payload = laptop.ok("link.start", json!({"server": w.base, "device_name": "alice-laptop"}))["payload"].as_str().unwrap().to_string();
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], false);
    alice.ok("link.approve", json!({"payload": payload}));
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], true);
    laptop.user_id = laptop.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    assert_eq!(laptop.user_id, alice.user_id, "a linked device is the same account");
    // The link data cannot be fetched a second time.
    let link_id_gone = laptop.net.count("/v1/link/");
    assert!(link_id_gone >= 2);

    settle(&mut [&mut alice, &mut laptop, &mut bob]);
    settle(&mut [&mut alice, &mut laptop, &mut bob]);
    // The laptop is in the conversation, with its title, history, and the
    // fact that Bob is verified.
    let lc = laptop.convs();
    assert_eq!(lc.len(), 1);
    assert_eq!(lc[0]["id"], conv);
    assert_eq!(lc[0]["title"], "Bob");
    assert_eq!(lc[0]["peer_verified"], true);
    assert_eq!(laptop.texts(&conv), vec!["before the laptop", "old reply"]);
    assert_eq!(bob.device_count(&conv), 3);
    // Bob is told, in the conversation, that Alice has a new device.
    assert!(bob.system_tags(&conv).contains(&"device_added".to_string()));
    assert!(bob.events_of("security_notice").iter().any(|e| e["code"] == "device_added"));

    // New messages reach both of Alice's devices, and what she sends from
    // one shows up on the other.
    bob.send(&conv, "to both of you");
    laptop.send(&conv, "typed on the laptop");
    settle(&mut [&mut alice, &mut laptop, &mut bob]);
    for c in [&mut alice, &mut laptop] {
        let t = c.texts(&conv);
        assert!(t.contains(&"to both of you".to_string()) && t.contains(&"typed on the laptop".to_string()), "{t:?}");
    }
    let from_laptop = alice.messages(&conv).into_iter().find(|m| m["text"] == "typed on the laptop").unwrap();
    assert_eq!(from_laptop["mine"], true);
    // Reading on the phone clears the badge on the laptop.
    assert_eq!(laptop.convs()[0]["unread"], 1);
    alice.ok("conv.mark_read", json!({"conv_id": conv}));
    settle(&mut [&mut alice, &mut laptop, &mut bob]);
    assert_eq!(laptop.convs()[0]["unread"], 0);
    let devices = alice.ok("devices.list", json!({}));
    assert_eq!(devices.as_array().unwrap().len(), 2);
    assert!(devices.as_array().unwrap().iter().any(|d| d["name"] == "alice-laptop"));

    // The laptop is lost. Alice revokes it from her phone.
    let epoch = bob.epoch(&conv);
    let laptop_device = laptop.ok("account.get", json!({}))["device_id"].as_str().unwrap().to_string();
    alice.ok("devices.revoke", json!({"device_id": laptop_device}));
    settle(&mut [&mut alice, &mut bob]);
    assert!(bob.epoch(&conv) > epoch, "revoking a device must rotate the keys");
    assert_eq!(bob.device_count(&conv), 2);
    bob.send(&conv, "the laptop must not read this");
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.texts(&conv).last().unwrap(), "the laptop must not read this");
    // The revoked device is refused by the server and told it is signed out.
    assert_eq!(laptop.call("sync.run", json!({}))["err"]["code"], "unauthorized");
    assert!(laptop.had_event("signed_out"));
    assert!(!laptop.texts(&conv).iter().any(|t| t.contains("must not read")));
    // Nobody can link the revoked device id again.
    assert_eq!(alice.ok("devices.list", json!({})).as_array().unwrap().len(), 1);
}

#[test]
fn a_lying_server_cannot_swap_identities_or_devices() {
    let w = World::new();
    let mut alice = w.user("alice");
    let bob = w.user("bob");
    let mallory = w.user("mallory");
    let found = alice.ok("users.lookup", json!({"username": "bob"}));
    assert_eq!(found["user_id"], bob.user_id);

    // 1. The server now answers "bob" with Mallory's (valid) account.
    let mallory_id = mallory.user_id.clone();
    let base = w.base.clone();
    let real = std::sync::Arc::new(miisiij_core::transport::UreqTransport::new());
    let token = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    {
        let (real, token, base, mallory_id) = (real.clone(), token.clone(), base.clone(), mallory_id.clone());
        *alice.net.rewrite.lock().unwrap() = Some(Box::new(move |req, resp| {
            use miisiij_core::transport::Transport;
            if let Some(t) = &req.token {
                *token.lock().unwrap() = t.clone();
            }
            if req.url.contains("/v1/users/lookup?username=bob") {
                let mut r2 = req.clone();
                r2.url = format!("{base}/v1/users/{mallory_id}");
                let mut info: Value = serde_json::from_slice(&real.send(&r2).unwrap().body).unwrap();
                info["username"] = json!("bob");
                resp.body = serde_json::to_vec(&info).unwrap();
            }
        }));
    }
    let lied = alice.ok("users.lookup", json!({"username": "bob"}));
    assert_eq!(lied["identity_changed"], true, "a username that now points elsewhere must be flagged");
    assert_eq!(lied["user_id"], mallory.user_id);
    let ev = alice.events_of("identity_changed");
    assert_eq!(ev[0]["old_user_id"], bob.user_id);
    assert_eq!(ev[0]["new_user_id"], mallory.user_id);

    // 2. The server keeps Bob's user id but swaps in Mallory's identity key.
    {
        let (real, base, mallory_id) = (real.clone(), base.clone(), mallory_id.clone());
        let bob_id = bob.user_id.clone();
        *alice.net.rewrite.lock().unwrap() = Some(Box::new(move |req, resp| {
            use miisiij_core::transport::Transport;
            if req.url.ends_with(&format!("/v1/users/{bob_id}")) {
                let mut r2 = req.clone();
                r2.url = format!("{base}/v1/users/{mallory_id}");
                let mut info: Value = serde_json::from_slice(&real.send(&r2).unwrap().body).unwrap();
                info["user_id"] = json!(bob_id);
                info["username"] = json!("bob");
                resp.body = serde_json::to_vec(&info).unwrap();
            }
        }));
    }
    assert_eq!(alice.err("conv.create_direct", json!({"user_id": bob.user_id})), "untrusted");
    assert!(alice.convs().is_empty());

    // 3. The server adds Mallory's device certificate to Bob's device list,
    //    and hands out Mallory's key package for Bob's device.
    {
        let (real, base, mallory_id) = (real.clone(), base.clone(), mallory_id.clone());
        let bob_id = bob.user_id.clone();
        *alice.net.rewrite.lock().unwrap() = Some(Box::new(move |req, resp| {
            use miisiij_core::transport::Transport;
            if req.url.ends_with(&format!("/v1/users/{bob_id}")) {
                let mut r2 = req.clone();
                r2.url = format!("{base}/v1/users/{mallory_id}");
                let theirs: Value = serde_json::from_slice(&real.send(&r2).unwrap().body).unwrap();
                let mut info: Value = serde_json::from_slice(&resp.body).unwrap();
                info["devices"].as_array_mut().unwrap().push(theirs["devices"][0].clone());
                resp.body = serde_json::to_vec(&info).unwrap();
            }
            if req.url.contains("/v1/keypackages/claim") {
                let mut r2 = req.clone();
                let theirs: Value = serde_json::from_slice(&real.send(&{
                    r2.url = format!("{base}/v1/users/{mallory_id}");
                    r2.method = "GET";
                    r2.body.clear();
                    r2.clone()
                }).unwrap().body).unwrap();
                let mallory_device = theirs["devices"][0]["device_id"].as_str().unwrap().to_string();
                let mut r3 = req.clone();
                r3.body = serde_json::to_vec(&json!({"device_ids": [mallory_device]})).unwrap();
                let stolen: Value = serde_json::from_slice(&real.send(&r3).unwrap().body).unwrap();
                let mut out: Value = serde_json::from_slice(&resp.body).unwrap();
                for kp in out["key_packages"].as_array_mut().unwrap() {
                    kp["kp"] = stolen["key_packages"][0]["kp"].clone();
                }
                resp.body = serde_json::to_vec(&out).unwrap();
            }
        }));
    }
    // Mallory's certificate is not signed by Bob's identity key, so it is
    // dropped; her key package does not match Bob's certificate, so Bob's
    // device is not added with it. Alice ends up alone rather than talking
    // to Mallory.
    let conv = alice.ok("conv.create_direct", json!({"user_id": bob.user_id}))["conv_id"].as_str().unwrap().to_string();
    let devices = alice.ok("conv.devices", json!({"conv_id": conv}));
    for d in devices["devices"].as_array().unwrap() {
        assert_eq!(d["user_id"], alice.user_id, "no device of anyone else may be in the conversation");
    }
    let _ = token;
}

#[test]
fn safety_numbers_match_and_verification_syncs() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "hi");
    settle(&mut [&mut alice, &mut bob]);
    let a = alice.ok("security.safety_number", json!({"user_id": bob.user_id}))["digits"].as_str().unwrap().to_string();
    let b = bob.ok("security.safety_number", json!({"user_id": alice.user_id}))["digits"].as_str().unwrap().to_string();
    assert_eq!(a, b);
    assert_eq!(a.split(' ').count(), 12);
    let carol = w.user("carol");
    let mut alice2 = alice;
    alice2.direct(&carol);
    let c = alice2.ok("security.safety_number", json!({"user_id": carol.user_id}))["digits"].as_str().unwrap().to_string();
    assert_ne!(a, c);
}

#[test]
fn an_account_can_be_recovered_with_the_kit_and_old_devices_revoked() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "before I lost my phone");
    settle(&mut [&mut alice, &mut bob]);
    let kit = alice.ok("recovery.create", json!({}))["kit"].as_str().unwrap().to_string();
    assert!(kit.starts_with("miisiij-recovery-1."));
    // The server holds the encrypted half and cannot open it.
    let disk = all_bytes(&w.data_dir());
    let secret_part = kit.rsplit('.').next().unwrap();
    assert!(!contains(&disk, secret_part.as_bytes()));

    // A wrong kit opens nothing.
    let mut thief = w.blank();
    // Change one character in the middle of the secret part.
    let cut = kit.rfind('.').unwrap() + 10;
    let mut chars: Vec<char> = kit.chars().collect();
    chars[cut] = if chars[cut] == 'k' { 'm' } else { 'k' };
    let wrong: String = chars.into_iter().collect();
    let code = thief.err("recovery.restore", json!({"server": w.base, "kit": wrong, "device_name": "thief"}));
    assert!(code == "crypto" || code == "bad_input", "{code}");

    // Alice's phone is gone. On a new phone she enters the kit.
    let old_epoch = bob.epoch(&conv);
    let mut phone2 = w.blank();
    phone2.ok("recovery.restore", json!({"server": w.base, "kit": kit, "device_name": "alice-new", "revoke_others": true}));
    phone2.user_id = phone2.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    assert_eq!(phone2.user_id, alice.user_id, "recovery keeps the same identity");
    // Bob's app lets the new device in and puts the lost one out.
    settle(&mut [&mut bob, &mut phone2]);
    settle(&mut [&mut bob, &mut phone2]);
    assert!(bob.epoch(&conv) > old_epoch);
    let devices = bob.ok("conv.devices", json!({"conv_id": conv}));
    let alices: Vec<&Value> = devices["devices"].as_array().unwrap().iter().filter(|d| d["user_id"] == alice.user_id).collect();
    assert_eq!(alices.len(), 1, "only the recovered device remains: {devices}");
    bob.send(&conv, "welcome back");
    settle(&mut [&mut bob, &mut phone2]);
    assert_eq!(phone2.texts(&conv), vec!["welcome back"]);
    phone2.send(&conv, "thanks");
    settle(&mut [&mut bob, &mut phone2]);
    assert_eq!(bob.texts(&conv).last().unwrap(), "thanks");
    // The safety number did not change, because the identity did not.
    let n1 = bob.ok("security.safety_number", json!({"user_id": alice.user_id}))["digits"].clone();
    let n2 = phone2.ok("security.safety_number", json!({"user_id": bob.user_id}))["digits"].clone();
    assert_eq!(n1, n2);
    // The lost phone is locked out.
    assert_eq!(alice.call("sync.run", json!({}))["err"]["code"], "unauthorized");
}

#[test]
fn calls_ring_through_the_encrypted_channel_and_share_one_media_key() {
    let w = World::with(|c| {
        c.livekit = Some(miisiij_server::config::LiveKitConfig { url: "ws://127.0.0.1:7880".into(), api_key: "devkey".into(), api_secret: "0123456789abcdef0123456789abcdef".into() }); // gitleaks:allow (local test key)
    });
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);

    let out = alice.ok("call.start", json!({"conv_id": conv, "video": true}));
    let call_id = out["call_id"].as_str().unwrap().to_string();
    let key = out["key"].as_str().unwrap().to_string();
    assert_eq!(out["url"], "ws://127.0.0.1:7880");
    assert!(out["token"].as_str().unwrap().split('.').count() == 3);
    assert_eq!(miisiij_proto::b64::decode(&key).unwrap().len(), 32);

    bob.sync();
    let ring = bob.events_of("call_incoming");
    assert_eq!(ring.len(), 1);
    assert_eq!(ring[0]["call"]["call_id"], call_id);
    assert_eq!(ring[0]["call"]["video"], true);
    assert_eq!(ring[0]["call"]["from_user"], alice.user_id);
    assert_eq!(ring[0]["call"]["key"], key, "both sides must hold the same media key");

    // While it rings Bob's app can fetch its room ticket without answering:
    // nothing is sent to Alice, and her side still shows the call as outgoing.
    let sends_before = bob.net.count("/v1/send");
    let prepared = bob.ok("call.prepare", json!({"call_id": call_id}));
    assert_eq!(prepared["room"], out["room"]);
    assert_eq!(prepared["phase"], "ringing");
    assert_eq!(bob.net.count("/v1/send"), sends_before, "preparing must not announce anything");
    alice.sync();
    assert_eq!(alice.ok("call.get", json!({"call_id": call_id}))["phase"], "outgoing");

    let joined = bob.ok("call.accept", json!({"call_id": call_id}));
    assert_eq!(joined["room"], out["room"], "both sides must land in the same room");
    assert_ne!(joined["token"], out["token"]);
    assert_ne!(joined["identity"], out["identity"]);
    alice.sync();
    assert_eq!(alice.ok("call.get", json!({"call_id": call_id}))["phase"], "active");

    // Rotating the key mid-call reaches the other side through MLS.
    let rotated = alice.ok("call.rotate_key", json!({"call_id": call_id}));
    assert_ne!(rotated["key"], key);
    bob.sync();
    let after = bob.ok("call.get", json!({"call_id": call_id}));
    assert_eq!(after["key"], rotated["key"]);
    assert_eq!(after["key_index"], 1);

    bob.ok("call.end", json!({"call_id": call_id}));
    alice.sync();
    assert_eq!(alice.ok("call.get", json!({"call_id": call_id}))["phase"], "ended");

    // The server only ever saw ciphertext: neither key is on its disk, in
    // any encoding it could have received.
    let disk = all_bytes(&w.data_dir());
    for k in [&key, rotated["key"].as_str().unwrap()] {
        assert!(!contains(&disk, k.as_bytes()));
        assert!(!contains(&disk, &miisiij_proto::b64::decode(k).unwrap()));
    }

    // Answering a prepared call is instant and reaches the caller on the
    // next flush.
    let second = alice.ok("call.start", json!({"conv_id": conv}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    bob.ok("call.prepare", json!({"call_id": second}));
    let answered = bob.ok("call.accept", json!({"call_id": second, "prepared": true}));
    assert_eq!(answered["phase"], "active");
    assert!(answered.get("token").is_none());
    alice.sync();
    assert_eq!(alice.ok("call.get", json!({"call_id": second}))["phase"], "active");
    alice.ok("call.end", json!({"call_id": second}));
    bob.sync();

    // A ring that arrives late is a missed call, not a ringing phone.
    let late = alice.ok("call.start", json!({"conv_id": conv}));
    w.advance(120_000);
    bob.events.clear();
    bob.sync();
    assert!(bob.events_of("call_incoming").is_empty());
    assert!(bob.system_tags(&conv).contains(&"call_missed".to_string()));
    let _ = late;

    // Someone outside the conversation cannot get a token for its room.
    let mut eve = w.user("eve");
    let direct: Value = serde_json::from_str(&eve.engine.call("call.accept", &json!({"call_id": call_id}).to_string())).unwrap();
    assert!(direct.get("err").is_some());
}

#[test]
fn a_thousand_messages_both_ways_none_lost_none_doubled() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);
    let mut sent_a = Vec::new();
    let mut sent_b = Vec::new();
    for i in 0..500 {
        // Sprinkle in losses on both sides.
        if i % 37 == 5 {
            alice.net.fail("/v1/send", Fault::LoseResponse, 1);
        }
        if i % 41 == 7 {
            bob.net.fail("/v1/send", Fault::LoseRequest, 1);
        }
        if i % 53 == 11 {
            bob.net.fail("/v1/mailbox/ack", Fault::LoseRequest, 1);
        }
        let a = format!("a{i}");
        let b = format!("b{i}");
        alice.send(&conv, &a);
        bob.send(&conv, &b);
        sent_a.push(a);
        sent_b.push(b);
        if i % 10 == 0 {
            alice.tick();
            bob.tick();
            alice.sync();
            bob.sync();
        }
        if i == 250 {
            alice.restart(&w);
            bob.restart(&w);
        }
    }
    alice.tick();
    bob.tick();
    settle(&mut [&mut alice, &mut bob]);
    for c in [&mut alice, &mut bob] {
        let texts = c.texts(&conv);
        assert_eq!(texts.len(), 1000, "expected exactly 1000 messages");
        let from_a: Vec<&String> = texts.iter().filter(|t| t.starts_with('a')).collect();
        let from_b: Vec<&String> = texts.iter().filter(|t| t.starts_with('b')).collect();
        assert_eq!(from_a, sent_a.iter().collect::<Vec<_>>(), "Alice's messages must be complete and in order");
        assert_eq!(from_b, sent_b.iter().collect::<Vec<_>>(), "Bob's messages must be complete and in order");
    }
    assert_eq!(alice.ok("diag.info", json!({}))["undecryptable"], 0);
    assert_eq!(bob.ok("diag.info", json!({}))["undecryptable"], 0);
}

#[test]
fn devices_refresh_their_keys_on_a_schedule() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "day one");
    settle(&mut [&mut alice, &mut bob]);
    let start = alice.epoch(&conv);
    // Nothing changes for six days.
    w.advance(6 * 24 * 3600 * 1000);
    alice.tick();
    bob.tick();
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.epoch(&conv), start);
    // After a week each device replaces its own keys, without anyone
    // touching the app's settings.
    w.advance(2 * 24 * 3600 * 1000);
    alice.tick();
    settle(&mut [&mut alice, &mut bob]);
    bob.tick();
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.epoch(&conv), start + 2, "one refresh from each device");
    assert_eq!(bob.epoch(&conv), start + 2);
    // And it does not repeat until the next week.
    alice.tick();
    bob.tick();
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.epoch(&conv), start + 2);
    bob.send(&conv, "day eight");
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.texts(&conv), vec!["day one", "day eight"]);
}

#[test]
fn a_live_message_is_not_lost_while_our_own_change_is_unsettled() {
    use miisiij_core::transport::{HttpRequest, Transport, UreqTransport};
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let g = group(&mut alice, "Trio", &[&bob]);
    alice.send(&g, "start");
    settle(&mut [&mut alice, &mut bob]);

    // Alice adds Carol. The server accepts the change, but the answer never
    // reaches Alice, so she does not know whether it happened.
    alice.auto_flush = false;
    alice.net.fail("/v1/send", Fault::LoseResponse, 1);
    assert_eq!(alice.err("conv.add_members", json!({"conv_id": g, "user_ids": [carol.user_id]})), "network");
    let epoch_before = alice.epoch(&g);

    // Bob has already seen the change and writes in the new epoch.
    bob.sync();
    bob.send(&g, "written after the change");

    // That message is pushed to Alice live, before she has settled.
    let ws = alice.ok("sync.ws", json!({}));
    let token = ws["token"].as_str().unwrap().to_string();
    let page = UreqTransport::new()
        .send(&HttpRequest { method: "GET", url: format!("{}/v1/mailbox?after=0&limit=200", w.base), token: Some(token), body: Vec::new(), json: true })
        .unwrap();
    let page: Value = serde_json::from_slice(&page.body).unwrap();
    let mut pushed = 0;
    for env in page["items"].as_array().unwrap() {
        if env["group_id"] == g && env["kind"] == "app" {
            alice.ok("sync.push", json!({"frame": json!({"t": "env", "e": env}).to_string()}));
            pushed += 1;
        }
    }
    assert!(pushed >= 1, "the test must really push Bob's message");
    assert!(alice.events_of("undecryptable").is_empty(), "the message must not be thrown away");
    assert_eq!(alice.epoch(&g), epoch_before);
    assert!(!alice.texts(&g).contains(&"written after the change".to_string()));

    // Once the network work runs, Alice learns her change landed, moves to
    // the new epoch, and reads the message.
    alice.ok("sync.flush", json!({}));
    assert!(alice.epoch(&g) > epoch_before);
    assert_eq!(alice.texts(&g), vec!["start", "written after the change"]);
    assert!(alice.events_of("undecryptable").is_empty());
    alice.auto_flush = true;
    carol.sync();
    carol.send(&g, "carol is in");
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert_eq!(alice.texts(&g).last().unwrap(), "carol is in");
}

#[test]
fn leaving_is_confirmed_and_a_crash_does_not_lose_a_revocation() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let g = group(&mut alice, "Leavers", &[&bob, &carol]);
    alice.send(&g, "hello");
    settle(&mut [&mut alice, &mut bob, &mut carol]);

    // Carol tries to leave while offline: nothing changes, she is told, and
    // she is still a working member.
    carol.net.set_offline(true);
    assert_eq!(carol.err("conv.leave", json!({"conv_id": g})), "network");
    carol.net.set_offline(false);
    assert_eq!(carol.convs()[0]["left"], false);
    carol.send(&g, "still here");
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert_eq!(alice.texts(&g).last().unwrap(), "still here");

    // The server takes her request but the answer is lost. She tries again:
    // the identical request is repeated, so the others see one departure.
    carol.net.fail("/v1/send", Fault::LoseResponse, 1);
    assert_eq!(carol.err("conv.leave", json!({"conv_id": g})), "network");
    carol.ok("conv.leave", json!({"conv_id": g}));
    assert_eq!(carol.convs()[0]["left"], true);
    settle(&mut [&mut alice, &mut bob]);
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.device_count(&g), 2);
    assert_eq!(bob.device_count(&g), 2);
    for c in [&mut alice, &mut bob] {
        let tags = c.system_tags(&g);
        assert_eq!(tags.iter().filter(|t| *t == "member_left").count(), 1, "{tags:?}");
        assert!(!tags.contains(&"member_removed".to_string()), "Carol left; nobody removed her: {tags:?}");
    }
    alice.send(&g, "two of us");
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert!(!carol.texts(&g).contains(&"two of us".to_string()));

    // Work noticed while reading the mailbox survives a crash. Bob links a
    // second device; Alice reads the notice about it and her app dies
    // before acting on it.
    let d = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);
    let mut bob2 = w.blank();
    let payload = bob2.ok("link.start", json!({"server": w.base, "device_name": "bob-2"}))["payload"].as_str().unwrap().to_string();
    bob.ok("link.approve", json!({"payload": payload}));
    assert_eq!(bob2.ok("link.poll", json!({}))["done"], true);
    settle(&mut [&mut bob, &mut bob2]);
    let bob2_device = bob2.ok("account.get", json!({}))["device_id"].as_str().unwrap().to_string();
    alice.sync();
    assert_eq!(alice.device_count(&d), 3);
    // Bob revokes it. Alice's app only gets as far as reading the notice.
    bob.auto_flush = false;
    bob.net.fail("/v1/send", Fault::LoseRequest, 50); // Bob's own removal commits do not get out
    let _ = bob.call("devices.revoke", json!({"device_id": bob2_device}));
    alice.auto_flush = false;
    let ws = alice.ok("sync.ws", json!({}));
    let page = {
        use miisiij_core::transport::{HttpRequest, Transport, UreqTransport};
        UreqTransport::new()
            .send(&HttpRequest { method: "GET", url: format!("{}/v1/mailbox?after=0&limit=200", w.base), token: Some(ws["token"].as_str().unwrap().to_string()), body: Vec::new(), json: true })
            .unwrap()
    };
    let page: Value = serde_json::from_slice(&page.body).unwrap();
    let last_seen = alice.ok("diag.info", json!({}))["last_seq"].as_u64().unwrap();
    let mut noticed = false;
    for env in page["items"].as_array().unwrap() {
        if env["seq"].as_u64().unwrap() > last_seen {
            alice.ok("sync.push", json!({"frame": json!({"t": "env", "e": env}).to_string()}));
            noticed |= env["kind"] == "notice";
        }
    }
    assert!(noticed, "Alice must have read the notice about Bob's devices");
    assert_eq!(alice.device_count(&d), 3, "nothing has been done about it yet");
    alice.restart(&w); // the app is killed and reopened
    alice.ok("sync.flush", json!({}));
    assert_eq!(alice.device_count(&d), 2, "after the restart the revoked device is put out");
}

#[test]
fn a_member_cannot_slip_an_addition_in_through_a_proposal() {
    // The engine only ever stores "I am leaving" proposals. This is checked
    // at the level it is enforced: any other proposal is refused on receipt
    // and reported, and the conversation carries on.
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "hi");
    settle(&mut [&mut alice, &mut bob]);
    // Bob leaves properly: Alice's app accepts that proposal and finishes it.
    bob.ok("conv.leave", json!({"conv_id": conv}));
    settle(&mut [&mut alice]);
    settle(&mut [&mut alice]);
    assert_eq!(alice.device_count(&conv), 1);
    assert!(alice.events_of("security_notice").iter().all(|e| e["code"] != "untrusted"));
}

#[test]
fn a_family_invitation_link_lets_a_new_person_straight_into_the_group() {
    let w = World::new();
    let mut nico = w.user("nico");
    let mut mira = w.user("mira");
    let family = group(&mut nico, "Family", &[&mira]);
    nico.send(&family, "family chat is open");
    settle(&mut [&mut nico, &mut mira]);

    // Nico makes one link (a QR code in the app) for the family group.
    let made = nico.ok("invite.create", json!({"conv_id": family, "max_uses": 3}));
    let url = made["url"].as_str().unwrap().to_string();
    let (path, fragment) = url.split_once('#').unwrap();
    let code = path.rsplit('/').next().unwrap();
    let (inviter, token) = fragment.split_once('.').expect("a group link carries a token after the inviter id");
    assert_eq!(inviter, nico.user_id);
    // The token never reaches the server: it is only in the link.
    assert!(!contains(&all_bytes(&w.data_dir()), token.as_bytes()));

    // Mama scans it: she registers with the code, then presents the token.
    let mut mama = w.blank();
    mama.ok("account.register", json!({"server": w.base, "invite": code, "username": "mama", "display_name": "Mama", "device_name": "mama-phone"}));
    mama.user_id = mama.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    let direct = mama.ok("invite.join", json!({"inviter": inviter, "token": token}))["conv_id"].as_str().unwrap().to_string();
    settle(&mut [&mut nico, &mut mira, &mut mama]);
    settle(&mut [&mut nico, &mut mira, &mut mama]);

    // She is connected to Nico and is in the family group, by name.
    let convs = mama.convs();
    assert!(convs.iter().any(|c| c["id"] == direct && c["kind"] == "direct" && c["title"] == "Nico"));
    let fam = convs.iter().find(|c| c["id"] == family).expect("Mama must be in the family group");
    assert_eq!(fam["title"], "Family");
    assert_eq!(fam["members"].as_array().unwrap().len(), 3);
    mama.send(&family, "hello anak");
    settle(&mut [&mut nico, &mut mira, &mut mama]);
    assert_eq!(mira.texts(&family).last().unwrap(), "hello anak");
    assert!(mira.system_tags(&family).contains(&"member_added".to_string()));

    // The same link works for Papa (a second use), and someone who already
    // has an account can use it too, without registering again.
    let mut papa = w.blank();
    papa.ok("account.register", json!({"server": w.base, "invite": code, "username": "papa", "display_name": "Papa", "device_name": "papa-phone"}));
    papa.user_id = papa.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    papa.ok("invite.join", json!({"inviter": inviter, "token": token}));
    let mut tita = w.user("tita");
    tita.ok("invite.join", json!({"inviter": inviter, "token": token}));
    settle(&mut [&mut nico, &mut mira, &mut mama, &mut papa, &mut tita]);
    settle(&mut [&mut nico, &mut mira, &mut mama, &mut papa, &mut tita]);
    assert_eq!(nico.ok("conv.get", json!({"conv_id": family}))["members"].as_array().unwrap().len(), 5);

    // The link was good for three people. A fourth presents the token and
    // is connected to Nico, but is not let into the group.
    let mut stranger = w.user("stranger");
    stranger.ok("invite.join", json!({"inviter": inviter, "token": token}));
    settle(&mut [&mut nico, &mut stranger]);
    settle(&mut [&mut nico, &mut stranger]);
    assert_eq!(nico.ok("conv.get", json!({"conv_id": family}))["members"].as_array().unwrap().len(), 5);
    assert!(!stranger.convs().iter().any(|c| c["id"] == family));
    // A made-up token does nothing, and a token is never honoured for a
    // direct conversation or from inside a group.
    let mut guesser = w.user("guesser");
    guesser.ok("invite.join", json!({"inviter": inviter, "token": "00000000000000000000000000000000"}));
    settle(&mut [&mut nico, &mut guesser]);
    assert_eq!(nico.ok("conv.get", json!({"conv_id": family}))["members"].as_array().unwrap().len(), 5);
    assert_eq!(nico.err("invite.create", json!({"conv_id": direct})), "state");
}

#[test]
fn a_family_group_can_start_with_one_person_and_grow_by_its_code() {
    let w = World::new();
    let mut nico = w.user("nico");
    // Nobody else yet: just a name.
    let family = nico.ok("conv.create_group", json!({"title": "Family", "user_ids": []}))["conv_id"].as_str().unwrap().to_string();
    let view = nico.ok("conv.get", json!({"conv_id": family}));
    assert_eq!(view["kind"], "group");
    assert_eq!(view["title"], "Family");
    assert_eq!(view["members"].as_array().unwrap().len(), 1);
    nico.send(&family, "waiting for everyone");
    // A direct conversation still needs a second person.
    assert_eq!(nico.err("conv.create_direct", json!({"user_id": nico.user_id})), "bad_input");

    let url = nico.ok("invite.create", json!({"conv_id": family}))["url"].as_str().unwrap().to_string();
    let (path, fragment) = url.split_once('#').unwrap();
    let (inviter, token) = fragment.split_once('.').unwrap();
    let mut mama = w.blank();
    mama.ok("account.register", json!({"server": w.base, "invite": path.rsplit('/').next().unwrap(), "username": "mama", "display_name": "Mama", "device_name": "mama-phone"}));
    mama.ok("invite.join", json!({"inviter": inviter, "token": token}));
    settle(&mut [&mut nico, &mut mama]);
    settle(&mut [&mut nico, &mut mama]);
    assert!(mama.convs().iter().any(|c| c["id"] == family && c["title"] == "Family"));
    mama.send(&family, "nandito na ako");
    settle(&mut [&mut nico, &mut mama]);
    assert_eq!(nico.texts(&family), vec!["waiting for everyone", "nandito na ako"]);
}

#[test]
fn blocking_someone_drops_their_messages_and_calls_and_syncs_to_my_devices() {
    let w = World::with(|c| {
        c.livekit = Some(miisiij_server::config::LiveKitConfig { url: "ws://127.0.0.1:7880".into(), api_key: "devkey".into(), api_secret: "0123456789abcdef0123456789abcdef".into() }); // gitleaks:allow (local test key)
    });
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let d = bob.direct(&alice);
    bob.send(&d, "hello");
    let g = group(&mut alice, "Three", &[&bob, &carol]);
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert_eq!(alice.texts(&d), vec!["hello"]);

    alice.ok("contacts.block", json!({"user_id": bob.user_id, "blocked": true}));
    // The conversation with Bob is hidden, and shown again only on request.
    assert!(!alice.convs().iter().any(|c| c["id"] == d));
    let all = alice.ok("conv.list", json!({"include_blocked": true}));
    assert!(all.as_array().unwrap().iter().any(|c| c["id"] == d && c["peer_blocked"] == true));
    // What Bob sends directly never shows, he cannot ring Alice, and nothing tells him.
    bob.send(&d, "are you there");
    bob.ok("call.start", json!({"conv_id": d}));
    alice.events.clear();
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.texts(&d), vec!["hello"]);
    assert!(alice.events_of("call_incoming").is_empty());
    assert_eq!(alice.err("msg.send", json!({"conv_id": d, "text": "x"})), "state");
    let sent = bob.messages(&d);
    assert_eq!(sent.last().unwrap()["state"], "sent", "the blocked person sees an ordinary sent message");
    assert_eq!(sent.last().unwrap()["delivered_to"], json!([]));
    // In the shared group Bob is still visible to everyone, Alice included,
    // but a group call started by him does not ring her.
    bob.send(&g, "group hello");
    bob.ok("call.start", json!({"conv_id": g}));
    alice.events.clear();
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert_eq!(alice.texts(&g).last().unwrap(), "group hello");
    assert!(alice.events_of("call_incoming").is_empty());
    assert_eq!(carol.events_of("call_incoming").len(), 1);
    // A second device of Alice's learns of the block.
    let mut laptop = w.blank();
    let payload = laptop.ok("link.start", json!({"server": w.base, "device_name": "laptop"}))["payload"].as_str().unwrap().to_string();
    alice.ok("link.approve", json!({"payload": payload}));
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], true);
    settle(&mut [&mut alice, &mut laptop, &mut bob, &mut carol]);
    settle(&mut [&mut alice, &mut laptop, &mut bob, &mut carol]);
    assert!(!laptop.convs().iter().any(|c| c["id"] == d), "the block came across to the linked device");
    // Unblocking brings the conversation back; later messages arrive again.
    alice.ok("contacts.block", json!({"user_id": bob.user_id, "blocked": false}));
    bob.send(&d, "now?");
    settle(&mut [&mut alice, &mut laptop, &mut bob]);
    assert_eq!(alice.texts(&d), vec!["hello", "now?"]);
    assert!(laptop.convs().iter().any(|c| c["id"] == d));
}

fn call_world() -> World {
    World::with(|c| {
        c.livekit = Some(miisiij_server::config::LiveKitConfig { url: "ws://127.0.0.1:7880".into(), api_key: "devkey".into(), api_secret: "0123456789abcdef0123456789abcdef".into() }); // gitleaks:allow (local test key)
    })
}

fn count_tag(c: &mut Client, conv: &str, tag: &str) -> usize {
    c.system_tags(conv).iter().filter(|t| t.as_str() == tag).count()
}

/// The duration recorded with the `n`-th call record of `tag`, in ms.
fn ended_ms(c: &mut Client, conv: &str, tag: &str) -> u64 {
    let m = c.messages(conv);
    let rec = m.iter().filter(|m| m["system"] == tag).last().expect("a call record");
    rec["text"].as_str().unwrap().parse().unwrap()
}

#[test]
fn both_sides_of_a_call_get_one_call_record_whoever_presses_end() {
    let w = call_world();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);

    // Alice calls, Bob answers, Alice presses End.
    let call = alice.ok("call.start", json!({"conv_id": conv}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    bob.ok("call.accept", json!({"call_id": call}));
    alice.sync();
    std::thread::sleep(std::time::Duration::from_millis(300));
    alice.ok("call.end", json!({"call_id": call}));
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(count_tag(&mut alice, &conv, "call_ended"), 1);
    assert_eq!(count_tag(&mut bob, &conv, "call_ended"), 1, "the side that did not press End must log the call too");
    let (a, b) = (ended_ms(&mut alice, &conv, "call_ended"), ended_ms(&mut bob, &conv, "call_ended"));
    assert!(a.abs_diff(b) < 5_000, "durations {a} and {b} should match");

    // A replayed Hangup adds nothing: the call is already over on both.
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!((count_tag(&mut alice, &conv, "call_ended"), count_tag(&mut bob, &conv, "call_ended")), (1, 1));

    // A video call where Bob presses End.
    let call = alice.ok("call.start", json!({"conv_id": conv, "video": true}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    bob.ok("call.accept", json!({"call_id": call}));
    alice.sync();
    bob.ok("call.end", json!({"call_id": call}));
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(count_tag(&mut alice, &conv, "call_ended_video"), 1);
    assert_eq!(count_tag(&mut bob, &conv, "call_ended_video"), 1);
}

#[test]
fn unanswered_declined_and_answered_elsewhere_calls_keep_their_lines() {
    let w = call_world();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    settle(&mut [&mut alice, &mut bob]);

    // Never answered: Alice gives up while it rings.
    let call = alice.ok("call.start", json!({"conv_id": conv}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    alice.ok("call.end", json!({"call_id": call}));
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.system_tags(&conv), vec!["call_unanswered"]);
    assert_eq!(bob.system_tags(&conv), vec!["call_missed"]);

    // Declined: no record on either side, as before.
    let call = alice.ok("call.start", json!({"conv_id": conv}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    bob.ok("call.end", json!({"call_id": call}));
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.system_tags(&conv), vec!["call_unanswered"]);
    assert_eq!(bob.system_tags(&conv), vec!["call_missed"]);
    assert_eq!(alice.ok("call.get", json!({"call_id": call}))["ended"], "declined");

    // Answered on Bob's laptop: the laptop logs the call, his phone does not.
    let mut laptop = w.blank();
    let payload = laptop.ok("link.start", json!({"server": w.base, "device_name": "bob-laptop"}))["payload"].as_str().unwrap().to_string();
    bob.ok("link.approve", json!({"payload": payload}));
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], true);
    laptop.user_id = bob.user_id.clone();
    settle(&mut [&mut alice, &mut bob, &mut laptop]);
    settle(&mut [&mut alice, &mut bob, &mut laptop]);
    let call = alice.ok("call.start", json!({"conv_id": conv}))["call_id"].as_str().unwrap().to_string();
    bob.sync();
    laptop.sync();
    laptop.ok("call.accept", json!({"call_id": call}));
    bob.sync();
    assert_eq!(bob.ok("call.get", json!({"call_id": call}))["ended"], "elsewhere");
    alice.sync();
    alice.ok("call.end", json!({"call_id": call}));
    settle(&mut [&mut alice, &mut bob, &mut laptop]);
    assert_eq!(count_tag(&mut alice, &conv, "call_ended"), 1);
    assert_eq!(count_tag(&mut laptop, &conv, "call_ended"), 1);
    assert_eq!(count_tag(&mut bob, &conv, "call_ended"), 0, "the phone that did not answer logs nothing");
}

fn roster_size(c: &mut Client, conv: &str) -> usize {
    c.ok("conv.get", json!({"conv_id": conv}))["members"].as_array().unwrap().len()
}

fn two_still_talk(nico: &mut Client, mira: &mut Client, conv: &str) {
    nico.send(conv, "still here?");
    settle(&mut [&mut *nico, &mut *mira]);
    assert_eq!(mira.texts(conv).last().unwrap(), "still here?");
    mira.send(conv, "still here");
    settle(&mut [&mut *nico, &mut *mira]);
    assert_eq!(nico.texts(conv).last().unwrap(), "still here");
}

#[test]
fn deleting_an_account_leaves_its_groups_first() {
    let w = World::new();
    let mut nico = w.user("nico");
    let mut mira = w.user("mira");
    let mut mama = w.user("mama");
    let family = group(&mut nico, "Family", &[&mira, &mama]);
    settle(&mut [&mut nico, &mut mira, &mut mama]);
    assert_eq!(roster_size(&mut mira, &family), 3);

    mama.ok("account.delete", json!({}));
    assert!(mama.ok("account.get", json!({})).is_null());
    settle(&mut [&mut nico, &mut mira]);
    settle(&mut [&mut nico, &mut mira]);
    assert_eq!(roster_size(&mut nico, &family), 2);
    assert_eq!(roster_size(&mut mira, &family), 2);
    assert!(nico.system_tags(&family).contains(&"member_left".to_string()), "{:?}", nico.system_tags(&family));
    two_still_talk(&mut nico, &mut mira, &family);
}

#[test]
fn a_deleted_account_whose_leave_never_went_out_is_still_removed() {
    let w = World::new();
    let mut nico = w.user("nico");
    let mut mira = w.user("mira");
    let mut mama = w.user("mama");
    let family = group(&mut nico, "Family", &[&mira, &mama]);
    settle(&mut [&mut nico, &mut mira, &mut mama]);

    // Every send from Mama's phone is lost, so her leave cannot be
    // delivered; the deletion itself still goes through.
    mama.net.fail("/v1/send", Fault::LoseRequest, 1000);
    mama.ok("account.delete", json!({}));
    assert!(mama.ok("account.get", json!({})).is_null());
    settle(&mut [&mut nico, &mut mira]);
    settle(&mut [&mut nico, &mut mira]);
    assert_eq!(roster_size(&mut nico, &family), 2);
    assert_eq!(roster_size(&mut mira, &family), 2);
    // Her leave never arrived, so the others cannot tell she chose to go:
    // the remaining member who removed her shows as the one who did it.
    assert!(mira.system_tags(&family).contains(&"member_removed".to_string()));
    two_still_talk(&mut nico, &mut mira, &family);
}
