//! The opt-in message archive, end to end against the real server: turning
//! it on, backing up, losing every device, recovering with the kit and
//! getting the history back, and every way it must fail closed.

mod common;

use base64::Engine as _;
use common::*;
use miisiij_core::archive;
use serde_json::{json, Value};
use std::path::PathBuf;

const NEEDS_KIT: &str = "Make a recovery kit first, so a new phone can open your backup.";

/// The one stored archive file of an account, if there is one.
fn archive_file(w: &World, user_id: &str) -> Option<PathBuf> {
    let dir = w.data_dir().join("archives").join(user_id);
    let files: Vec<PathBuf> = std::fs::read_dir(dir).ok()?.flatten().map(|e| e.path()).collect();
    assert!(files.len() <= 1, "one archive per account: {files:?}");
    files.into_iter().next()
}

/// The account record as this device stored it.
fn account_record(c: &Client) -> Value {
    let data = c.store.data.lock().unwrap();
    serde_json::from_slice(data.get(&b"A".to_vec()).expect("an account is stored")).unwrap()
}

fn b64url(s: &str) -> Vec<u8> {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(s).unwrap()
}

/// The archive key this device would derive.
fn key_of(c: &Client) -> [u8; 32] {
    archive::key_for(&b64url(account_record(c)["aik_secret"].as_str().unwrap()))
}

/// Turns the archive on, making the recovery kit it needs first.
fn enable(c: &mut Client) -> String {
    let kit = c.ok("recovery.create", json!({}))["kit"].as_str().unwrap().to_string();
    c.ok("archive.set_enabled", json!({"on": true}));
    kit
}

fn recover(w: &World, kit: &str, name: &str) -> Client {
    let mut phone = w.blank();
    phone.ok("recovery.restore", json!({"server": w.base, "kit": kit, "device_name": name, "revoke_others": true}));
    phone.user_id = phone.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    phone
}

fn total_messages(c: &mut Client) -> u64 {
    c.ok("diag.info", json!({}))["messages"].as_u64().unwrap()
}

#[test]
fn turning_it_on_needs_a_recovery_kit_and_offers_the_sentence_to_show() {
    let w = World::new();
    let mut alice = w.user("alice");
    let status = alice.ok("archive.status", json!({}));
    assert_eq!(status["enabled"], false, "off by default");
    assert_eq!(status["due"], false);
    assert_eq!(
        status["notice"],
        "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too."
    );
    assert_eq!(alice.ok("archive.due", json!({}))["due"], false);
    let out = alice.call("archive.set_enabled", json!({"on": true}));
    assert_eq!(out["err"]["code"], "archive_needs_kit");
    assert_eq!(out["err"]["message"], NEEDS_KIT);
    assert_eq!(alice.ok("archive.status", json!({}))["enabled"], false);
    assert_eq!(alice.err("archive.backup_now", json!({})), "archive_off");

    enable(&mut alice);
    let status = alice.ok("archive.status", json!({}));
    assert_eq!(status["enabled"], true);
    assert_eq!(status["due"], true, "never backed up yet");
    assert!(status["last_success"].is_null());
}

#[test]
fn a_fresh_phone_gets_its_history_back_in_order_from_the_right_people() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "first from alice");
    settle(&mut [&mut alice, &mut bob]);
    let reply = bob.send(&conv, "first from bob");
    settle(&mut [&mut alice, &mut bob]);
    let typo = alice.send(&conv, "secnod from alice");
    alice.ok("msg.edit", json!({"conv_id": conv, "id": typo, "text": "second from alice"}));
    alice.ok("msg.react", json!({"conv_id": conv, "id": reply, "emoji": "👍"}));
    let family = alice.ok("conv.create_group", json!({"title": "Family", "user_ids": [bob.user_id]}))["conv_id"].as_str().unwrap().to_string();
    settle(&mut [&mut alice, &mut bob]);
    bob.send(&family, "hello family");
    settle(&mut [&mut alice, &mut bob]);
    let before_direct = alice.texts(&conv);
    assert_eq!(before_direct, vec!["first from alice", "first from bob", "second from alice"]);

    let kit = enable(&mut alice);
    let done = alice.ok("archive.backup_now", json!({}));
    assert_eq!(done["uploaded"], true);
    assert_eq!(done["messages"], 4);
    assert_eq!(done["conversations"], 2);
    let size = done["size"].as_u64().unwrap();
    assert_eq!(size, 65_536 + 19 + 16, "a small history is padded to the smallest bucket");
    // Called again with nothing new: nothing is sent, and it says so.
    let uploads = alice.net.count("PUT");
    let again = alice.ok("archive.backup_now", json!({}));
    assert_eq!(again["uploaded"], false);
    assert_eq!(again["message"], "Nothing has changed since the last backup.");
    assert_eq!(alice.net.count("PUT"), uploads);
    assert_eq!(alice.ok("archive.status", json!({}))["size"], size);

    // Alice loses her phone. A new phone recovers the account with the kit.
    let mut phone = recover(&w, &kit, "alice-new");
    assert!(phone.convs().is_empty(), "nothing yet: the history is in the archive");
    let got = phone.ok("archive.restore", json!({}));
    assert_eq!(got["found"], true);
    assert_eq!((got["conversations"].as_u64(), got["messages"].as_u64(), got["already_present"].as_u64()), (Some(2), Some(4), Some(0)));
    assert_eq!(phone.texts(&conv), before_direct, "the same text, in the same order");
    let msgs = phone.messages(&conv);
    let senders: Vec<&str> = msgs.iter().map(|m| m["sender"].as_str().unwrap()).collect();
    assert_eq!(senders, vec![alice.user_id.as_str(), bob.user_id.as_str(), alice.user_id.as_str()]);
    assert_eq!(msgs[0]["mine"], true);
    assert_eq!(msgs[1]["sender_name"], "Bob");
    assert_eq!(msgs[1]["reactions"][&alice.user_id], json!(["👍"]));
    assert_eq!(msgs[2]["edited"], true);
    let view = phone.ok("conv.get", json!({"conv_id": conv}));
    assert_eq!((view["title"].as_str(), view["left"].as_bool(), view["restored"].as_bool()), (Some("Bob"), Some(true), Some(true)));
    let fam = phone.ok("conv.get", json!({"conv_id": family}));
    assert_eq!(fam["title"], "Family");
    assert_eq!(phone.texts(&family), vec!["hello family"]);
    // The switch comes back on, so backups go on from the new phone.
    assert_eq!(phone.ok("archive.status", json!({}))["enabled"], true);

    // Importing the same archive again changes nothing.
    let listed = phone.messages(&conv);
    let twice = phone.ok("archive.restore", json!({}));
    assert_eq!((twice["conversations"].as_u64(), twice["messages"].as_u64(), twice["already_present"].as_u64()), (Some(0), Some(0), Some(4)));
    assert_eq!(phone.messages(&conv), listed, "import twice equals import once");

    // Bob's app lets the new phone back in; the history stays, in order,
    // and the conversation works again.
    settle(&mut [&mut bob, &mut phone]);
    settle(&mut [&mut bob, &mut phone]);
    let view = phone.ok("conv.get", json!({"conv_id": conv}));
    assert_eq!((view["left"].as_bool(), view["restored"].as_bool()), (Some(false), Some(false)));
    bob.send(&conv, "welcome back");
    settle(&mut [&mut bob, &mut phone]);
    phone.send(&conv, "thanks");
    settle(&mut [&mut bob, &mut phone]);
    assert_eq!(phone.texts(&conv), vec!["first from alice", "first from bob", "second from alice", "welcome back", "thanks"]);
    // And a restore after that still adds nothing and moves nothing.
    phone.ok("archive.restore", json!({}));
    assert_eq!(phone.texts(&conv), vec!["first from alice", "first from bob", "second from alice", "welcome back", "thanks"]);
}

/// Everything secret this device holds, as byte strings: the identity and
/// device keys, the device token, and every key-sized value in the MLS
/// storage (group secrets, private encryption keys, init keys).
fn secrets_of(c: &Client) -> Vec<Vec<u8>> {
    let mut out = Vec::new();
    let acct = account_record(c);
    out.push(b64url(acct["aik_secret"].as_str().unwrap()));
    out.push(b64url(acct["sig_private"].as_str().unwrap()));
    out.push(acct["token"].as_str().unwrap().as_bytes().to_vec());
    fn walk(v: &Value, out: &mut Vec<Vec<u8>>) {
        match v {
            Value::Array(items) => {
                let bytes: Option<Vec<u8>> = items.iter().map(|x| x.as_u64().filter(|n| *n < 256).map(|n| n as u8)).collect();
                match bytes {
                    Some(b) if b.len() >= 32 => out.push(b),
                    _ => items.iter().for_each(|x| walk(x, out)),
                }
            }
            Value::Object(m) => m.values().for_each(|x| walk(x, out)),
            Value::String(s) if s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()) => out.push(hex::decode(s).unwrap()),
            _ => {}
        }
    }
    let data = c.store.data.lock().unwrap();
    for (k, v) in data.iter() {
        if k.first() == Some(&b'M') {
            if let Ok(json) = serde_json::from_slice::<Value>(v) {
                walk(&json, &mut out);
            }
        }
    }
    out
}

#[test]
fn the_archive_holds_no_keys_and_no_disappearing_or_deleted_messages() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "keep me");
    let gone = alice.send(&conv, "delete me for everyone");
    settle(&mut [&mut alice, &mut bob]);
    alice.ok("msg.delete", json!({"conv_id": conv, "id": gone, "for_everyone": true}));
    alice.ok("conv.set_disappearing", json!({"conv_id": conv, "secs": 3600}));
    alice.send(&conv, "vanish after an hour");
    settle(&mut [&mut alice, &mut bob]);
    bob.send(&conv, "vanishing reply");
    settle(&mut [&mut alice, &mut bob]);
    enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));

    let sealed = std::fs::read(archive_file(&w, &alice.user_id).unwrap()).unwrap();
    // The file on the server is ciphertext: not even the kept text shows.
    assert!(!contains(&sealed, b"keep me"));
    let plain = archive::unseal(&key_of(&alice), &sealed).unwrap();
    let text = String::from_utf8(plain.clone()).unwrap();
    assert!(text.contains("keep me"), "the opened archive is what was checked");
    for absent in ["delete me for everyone", "vanish after an hour", "vanishing reply"] {
        assert!(!text.contains(absent), "{absent} must not be in the archive");
    }

    let secrets = secrets_of(&alice);
    assert!(secrets.len() > 20, "the scan found the keys it is meant to look for ({})", secrets.len());
    let b64 = base64::engine::general_purpose::STANDARD_NO_PAD;
    let b64u = base64::engine::general_purpose::URL_SAFE_NO_PAD;
    for s in &secrets {
        for form in [s.clone(), hex::encode(s).into_bytes(), b64.encode(s).into_bytes(), b64u.encode(s).into_bytes()] {
            assert!(!contains(&plain, &form), "key material found in the archive");
        }
    }
    // The scan would have seen a key had it been there.
    let planted = format!("{text}{}", b64u.encode(&secrets[0]));
    assert!(contains(planted.as_bytes(), b64u.encode(&secrets[0]).as_bytes()));
}

#[test]
fn a_tampered_truncated_or_foreign_archive_imports_nothing() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "hello");
    settle(&mut [&mut alice, &mut bob]);
    let kit = enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));
    enable(&mut bob);
    bob.ok("archive.backup_now", json!({}));
    let path = archive_file(&w, &alice.user_id).unwrap();
    let good = std::fs::read(&path).unwrap();
    let bobs = std::fs::read(archive_file(&w, &bob.user_id).unwrap()).unwrap();

    let mut phone = recover(&w, &kit, "alice-new");
    let mut flipped = good.clone();
    flipped[good.len() / 2] ^= 0x01;
    let mut truncated = good.clone();
    truncated.truncate(good.len() - 40);
    let mut no_last_segment = good.clone();
    no_last_segment.truncate(19 + 65_536 + 16 - 1);
    for (label, bytes) in [("tampered", flipped), ("truncated", truncated), ("cut", no_last_segment), ("another account's", bobs)] {
        std::fs::write(&path, &bytes).unwrap();
        let out = phone.call("archive.restore", json!({}));
        assert_eq!(out["err"]["code"], "crypto", "{label}: {out}");
        assert_eq!(total_messages(&mut phone), 0, "{label}: nothing imported");
        assert!(phone.convs().is_empty(), "{label}: no conversation appeared");
    }
    std::fs::write(&path, &good).unwrap();
    assert_eq!(phone.ok("archive.restore", json!({}))["messages"], 1);
    assert_eq!(phone.texts(&conv), vec!["hello"]);
}

#[test]
fn the_switch_reaches_the_other_devices_and_turning_it_off_removes_the_copy() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut laptop = w.blank();
    let payload = laptop.ok("link.start", json!({"server": w.base, "device_name": "alice-laptop"}))["payload"].as_str().unwrap().to_string();
    alice.ok("link.approve", json!({"payload": payload}));
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], true);
    laptop.user_id = alice.user_id.clone();
    settle(&mut [&mut alice, &mut laptop]);
    settle(&mut [&mut alice, &mut laptop]);

    enable(&mut alice);
    settle(&mut [&mut alice, &mut laptop]);
    assert_eq!(laptop.ok("archive.status", json!({}))["enabled"], true, "the switch synced");
    // The laptop backs up too; the last upload is the one kept.
    alice.ok("archive.backup_now", json!({}));
    laptop.ok("archive.backup_now", json!({}));
    assert!(archive_file(&w, &alice.user_id).is_some());
    // Alice's phone sees the copy is no longer its own and uploads again.
    let again = alice.ok("archive.backup_now", json!({}));
    assert_eq!(again["uploaded"], true);

    alice.ok("archive.set_enabled", json!({"on": false}));
    assert!(archive_file(&w, &alice.user_id).is_none(), "the server copy is gone");
    assert_eq!(alice.ok("archive.status", json!({}))["enabled"], false);
    settle(&mut [&mut alice, &mut laptop]);
    assert_eq!(laptop.ok("archive.status", json!({}))["enabled"], false, "and the other device knows");
    assert_eq!(laptop.err("archive.backup_now", json!({})), "archive_off");
    assert!(archive_file(&w, &alice.user_id).is_none());
}

#[test]
fn turning_it_off_while_offline_finishes_the_removal_later() {
    let w = World::new();
    let mut alice = w.user("alice");
    enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));
    alice.net.set_offline(true);
    let out = alice.call("archive.set_enabled", json!({"on": false}));
    assert_eq!(out["err"]["code"], "network");
    assert_eq!(out["pending"], true);
    assert_eq!(alice.ok("archive.status", json!({}))["enabled"], false, "off on this device at once");
    assert!(archive_file(&w, &alice.user_id).is_some());
    alice.net.set_offline(false);
    alice.tick();
    assert!(archive_file(&w, &alice.user_id).is_none(), "removed when the network came back");
}

#[test]
fn deleting_the_account_removes_the_archive() {
    let w = World::new();
    let mut alice = w.user("alice");
    enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));
    assert!(archive_file(&w, &alice.user_id).is_some());
    alice.ok("account.delete", json!({}));
    assert!(archive_file(&w, &alice.user_id).is_none());
    assert!(!w.data_dir().join("archives").join(&alice.user_id).exists());
}

#[test]
fn the_size_cap_holds() {
    let w = World::with(|c| c.archive_max_bytes = 200_000);
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "small");
    settle(&mut [&mut alice, &mut bob]);
    enable(&mut alice);
    let ok = alice.ok("archive.backup_now", json!({}));
    assert!(ok["size"].as_u64().unwrap() <= 200_000);
    // Text that does not compress, more than the cap allows.
    for _ in 0..6 {
        let noise: Vec<u8> = (0..45_000).map(|_| rand_byte()).collect();
        alice.send(&conv, &base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(noise));
    }
    let uploads = alice.net.count("PUT");
    let out = alice.call("archive.backup_now", json!({}));
    assert_eq!(out["err"]["code"], "archive_too_large", "{out}");
    let msg = out["err"]["message"].as_str().unwrap();
    assert!(msg.starts_with("Your messages are too large to back up on this server"), "{msg}");
    assert_eq!(alice.net.count("PUT"), uploads, "nothing was sent");
    assert_eq!(alice.ok("archive.status", json!({}))["last_error"], msg);
    // The earlier copy is still there.
    assert!(archive_file(&w, &alice.user_id).is_some());
}

fn rand_byte() -> u8 {
    let mut b = [0u8; 1];
    getrandom(&mut b);
    b[0]
}

fn getrandom(buf: &mut [u8]) {
    use std::io::Read;
    std::fs::File::open("/dev/urandom").unwrap().read_exact(buf).unwrap();
}

#[test]
fn a_new_recovery_kit_later_still_opens_the_archive() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "before the new kit");
    settle(&mut [&mut alice, &mut bob]);
    let old_kit = enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));
    let new_kit = alice.ok("recovery.create", json!({}))["kit"].as_str().unwrap().to_string();
    assert_ne!(old_kit, new_kit);
    let mut phone = recover(&w, &new_kit, "alice-new");
    assert_eq!(phone.ok("archive.restore", json!({}))["messages"], 1);
    assert_eq!(phone.texts(&conv), vec!["before the new kit"]);
}

#[test]
fn a_server_restart_keeps_the_archive() {
    let mut w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "kept across a restart");
    settle(&mut [&mut alice, &mut bob]);
    let kit = enable(&mut alice);
    alice.ok("archive.backup_now", json!({}));
    let old = w.base.clone();
    w.restart_server();
    let mut phone = w.blank();
    phone.net.redirect(&old, &w.base);
    phone.ok("recovery.restore", json!({"server": old, "kit": kit, "device_name": "alice-new", "revoke_others": true}));
    assert_eq!(phone.ok("archive.restore", json!({}))["messages"], 1);
    assert_eq!(phone.texts(&conv), vec!["kept across a restart"]);
}

#[test]
fn due_follows_the_clock_and_a_check_with_nothing_new_counts() {
    let w = World::new();
    let mut alice = w.user("alice");
    let bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "one");
    enable(&mut alice);
    assert_eq!(alice.ok("archive.due", json!({}))["due"], true);
    alice.ok("archive.backup_now", json!({}));
    assert_eq!(alice.ok("archive.due", json!({}))["due"], false);
    w.advance(19 * 3600 * 1000);
    assert_eq!(alice.ok("archive.due", json!({}))["due"], false);
    w.advance(2 * 3600 * 1000);
    assert_eq!(alice.ok("archive.due", json!({}))["due"], true);
    let out = alice.ok("archive.backup_now", json!({}));
    assert_eq!(out["uploaded"], false);
    assert_eq!(alice.ok("archive.due", json!({}))["due"], false);
    let _ = bob;
}
