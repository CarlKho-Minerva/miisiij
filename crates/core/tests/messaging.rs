//! Two people, one conversation: encryption, delivery, loss, restarts.

mod common;
use common::*;
use serde_json::json;

#[test]
fn two_invited_users_exchange_encrypted_messages_with_receipts() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");

    let found = alice.ok("users.lookup", json!({"username": "bob"}));
    assert_eq!(found["user_id"], bob.user_id);
    assert_eq!(found["identity_changed"], false);

    let conv = alice.direct(&bob);
    let id = alice.send(&conv, "kumusta, bob");
    assert_eq!(alice.messages(&conv).iter().find(|m| m["id"] == id).unwrap()["state"], "sent");

    bob.sync();
    assert_eq!(bob.convs().len(), 1);
    assert_eq!(bob.convs()[0]["id"], conv);
    assert_eq!(bob.convs()[0]["kind"], "direct");
    assert_eq!(bob.convs()[0]["title"], "Alice");
    assert_eq!(bob.convs()[0]["unread"], 1);
    assert_eq!(bob.texts(&conv), vec!["kumusta, bob"]);

    // Delivery receipt goes back by itself; read receipt after Bob reads.
    alice.sync();
    let m = alice.messages(&conv).into_iter().find(|m| m["id"] == id).unwrap();
    assert_eq!(m["delivered_to"], json!([bob.user_id]));
    assert_eq!(m["read_by"], json!([]));
    bob.ok("conv.mark_read", json!({"conv_id": conv}));
    assert_eq!(bob.convs()[0]["unread"], 0);
    alice.sync();
    let m = alice.messages(&conv).into_iter().find(|m| m["id"] == id).unwrap();
    assert_eq!(m["read_by"], json!([bob.user_id]));

    // And the other direction.
    bob.send(&conv, "maayo man");
    alice.sync();
    assert_eq!(alice.texts(&conv), vec!["kumusta, bob", "maayo man"]);
    // Asking for the same person again returns the same conversation.
    assert_eq!(bob.direct(&alice), conv);
}

#[test]
fn the_server_never_holds_plaintext() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let mut carol = w.user("carol");
    let conv = alice.direct(&bob);
    alice.send(&conv, "MARKER-TEXT-7f3a91 the surprise is on saturday");
    let group = alice.ok("conv.create_group", json!({"title": "MARKER-TITLE-55c2", "user_ids": [bob.user_id, carol.user_id]}))["conv_id"].as_str().unwrap().to_string();
    alice.send(&group, "MARKER-GROUP-91be");
    let att = alice.ok("blob.upload", json!({"data": miisiij_proto_b64("MARKER-FILE-c0ffee attachment body"), "mime": "text/plain", "name": "MARKER-NAME-secret.txt"}));
    alice.ok("msg.send", json!({"conv_id": conv, "text": "see file", "attachments": [att]}));
    let first = alice.messages(&conv)[0]["id"].clone();
    alice.ok("msg.react", json!({"conv_id": conv, "id": first, "emoji": "MARKER-EMOJI"}));
    settle(&mut [&mut alice, &mut bob, &mut carol]);
    assert!(bob.texts(&conv).iter().any(|t| t.contains("MARKER-TEXT-7f3a91")));
    assert_eq!(bob.convs().iter().find(|c| c["id"] == group).unwrap()["title"], "MARKER-TITLE-55c2");

    // Everything the server has on disk: database, write-ahead log, blobs.
    let disk = all_bytes(&w.data_dir());
    assert!(disk.len() > 10_000, "the server should have stored something");
    for marker in ["MARKER-TEXT-7f3a91", "MARKER-TITLE-55c2", "MARKER-GROUP-91be", "MARKER-FILE-c0ffee", "MARKER-NAME-secret", "MARKER-EMOJI", "surprise"] {
        assert!(!contains(&disk, marker.as_bytes()), "the server stored plaintext: {marker}");
    }
    // The server does know usernames; that is expected and documented.
    assert!(contains(&disk, b"alice"));

    // Nor does a client leave plaintext or keys readable in its own store
    // file when it uses the encrypted log store.
    let log = miisiij_core::store::MemLog::default();
    let mut dave = w.blank();
    dave.engine = miisiij_core::Engine::open(
        Box::new(miisiij_core::store::LogStore::new(log.clone(), [7u8; 32])),
        dave.net.clone(),
        std::sync::Arc::new(|| 1_800_000_000_000),
    )
    .unwrap();
    let invite = w.server().invite(1);
    dave.ok("account.register", json!({"server": w.base, "invite": invite, "username": "dave", "display_name": "Dave", "device_name": "MARKER-DEVICE"}));
    dave.user_id = dave.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    let c2 = alice.direct(&dave);
    alice.send(&c2, "MARKER-LOCAL-aa11");
    dave.sync();
    assert_eq!(dave.texts(&c2), vec!["MARKER-LOCAL-aa11"]);
    let raw = log.0.lock().unwrap().clone();
    assert!(raw.len() > 1000);
    for marker in ["MARKER-LOCAL-aa11", "MARKER-DEVICE", "dave"] {
        assert!(!contains(&raw, marker.as_bytes()), "the local store holds readable data: {marker}");
    }
}

fn miisiij_proto_b64(s: &str) -> String {
    use base64::Engine;
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(s.as_bytes())
}

#[test]
fn messages_sent_while_offline_arrive_in_order_exactly_once() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    bob.sync();
    bob.net.set_offline(true);
    let expected: Vec<String> = (0..60).map(|i| format!("offline {i}")).collect();
    for t in &expected {
        alice.send(&conv, t);
    }
    assert_eq!(bob.call("sync.run", json!({}))["err"]["code"], "network");
    assert!(bob.texts(&conv).is_empty());
    bob.net.set_offline(false);
    bob.sync();
    assert_eq!(bob.texts(&conv), expected);
    bob.sync();
    assert_eq!(bob.texts(&conv), expected);
}

#[test]
fn a_lost_response_does_not_duplicate_and_a_lost_request_does_not_lose() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);

    // The server accepts the send but Alice never hears back.
    alice.net.fail("/v1/send", Fault::LoseResponse, 1);
    let id1 = alice.send(&conv, "one");
    assert_eq!(alice.messages(&conv).iter().find(|m| m["id"] == id1).unwrap()["state"], "sending");
    // The request itself is lost twice.
    alice.net.fail("/v1/send", Fault::LoseRequest, 2);
    alice.tick();
    alice.tick();
    let id2 = alice.send(&conv, "two");
    alice.tick();
    for id in [&id1, &id2] {
        assert_eq!(alice.messages(&conv).iter().find(|m| &m["id"] == id).unwrap()["state"], "sent");
    }
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["one", "two"]);
    assert_eq!(alice.texts(&conv), vec!["one", "two"]);
}

#[test]
fn sending_while_offline_queues_and_delivers_later() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.net.set_offline(true);
    let id = alice.send(&conv, "written in a tunnel");
    assert_eq!(alice.messages(&conv).iter().find(|m| m["id"] == id).unwrap()["state"], "sending");
    // The app is killed and reopened while still offline.
    alice.restart(&w);
    assert_eq!(alice.messages(&conv).iter().find(|m| m["id"] == id).unwrap()["state"], "sending");
    alice.net.set_offline(false);
    alice.tick();
    assert_eq!(alice.messages(&conv).iter().find(|m| m["id"] == id).unwrap()["state"], "sent");
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["written in a tunnel"]);
}

#[test]
fn a_crash_between_processing_and_acknowledging_does_not_duplicate() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    bob.sync();
    alice.send(&conv, "a");
    alice.send(&conv, "b");
    // Bob processes and saves, but the acknowledgement is lost and then the
    // app dies.
    bob.net.fail("/v1/mailbox/ack", Fault::LoseRequest, 5);
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["a", "b"]);
    bob.restart(&w);
    bob.net.fail("/v1/mailbox/ack", Fault::LoseRequest, 0);
    alice.send(&conv, "c");
    bob.sync(); // the server redelivers a and b along with c
    assert_eq!(bob.texts(&conv), vec!["a", "b", "c"]);
    assert_eq!(bob.convs()[0]["unread"], 3);
}

#[test]
fn a_crash_before_saving_loses_nothing() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    bob.sync();
    let before = bob.store.snapshot();
    alice.send(&conv, "must survive");
    // Bob's storage fails while he processes the message: nothing is saved,
    // nothing is acknowledged, and the engine refuses to go on.
    let acks = bob.net.count("/v1/mailbox/ack");
    bob.store.set_fail(true);
    assert_eq!(bob.call("sync.run", json!({}))["err"]["code"], "storage");
    assert!(bob.had_event("storage_failed"));
    assert_eq!(bob.net.count("/v1/mailbox/ack"), acks, "nothing may be acknowledged before it is saved");
    assert_eq!(bob.call("conv.list", json!({}))["err"]["code"], "storage");
    // The app restarts from what was on disk before.
    bob.store = before;
    bob.restart(&w);
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["must survive"]);
    bob.send(&conv, "got it");
    alice.sync();
    assert_eq!(alice.texts(&conv), vec!["must survive", "got it"]);
}

#[test]
fn everything_survives_client_and_server_restarts() {
    let mut w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "before");
    bob.sync();
    alice.send(&conv, "queued on the server");
    w.restart_server();
    // Clients remember the old address only inside their account; point
    // them at the new port the way a reverse proxy would.
    for c in [&mut alice, &mut bob] {
        let old = c.ok("account.get", json!({}))["server"].as_str().unwrap().to_string();
        let new = w.base.clone();
        *c.net.rewrite.lock().unwrap() = None;
        c.net.redirect(&old, &new);
        c.restart(&w);
    }
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["before", "queued on the server"]);
    bob.send(&conv, "after restart");
    alice.sync();
    assert_eq!(alice.texts(&conv), vec!["before", "queued on the server", "after restart"]);
    assert_eq!(alice.convs()[0]["title"], "Bob");
}

#[test]
fn replayed_and_forged_envelopes_are_ignored() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    bob.sync();
    // Capture what the server hands Bob.
    let captured = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let sink = captured.clone();
    *bob.net.rewrite.lock().unwrap() = Some(Box::new(move |req, resp| {
        if req.url.contains("/v1/mailbox?") {
            sink.lock().unwrap().push(String::from_utf8_lossy(&resp.body).into_owned());
        }
    }));
    alice.send(&conv, "only once");
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["only once"]);
    let page: serde_json::Value = serde_json::from_str(captured.lock().unwrap().iter().find(|p| p.contains("\"app\"")).unwrap()).unwrap();
    let env = page["items"].as_array().unwrap().iter().find(|e| e["kind"] == "app").unwrap().clone();

    // 1. The same envelope again, same sequence number: skipped.
    bob.ok("sync.push", json!({"frame": json!({"t": "env", "e": env}).to_string()}));
    // 2. The same ciphertext dressed up as a new live message: MLS refuses
    //    to decrypt a message key it has already used.
    let mut replay = env.clone();
    replay["seq"] = json!(0);
    replay["ephemeral"] = json!(true);
    bob.ok("sync.push", json!({"frame": json!({"t": "env", "e": replay}).to_string()}));
    // 3. Garbage that claims to be from Alice.
    let mut forged = env.clone();
    forged["seq"] = json!(0);
    forged["payload"] = json!(miisiij_proto_b64("not an mls message at all"));
    bob.ok("sync.push", json!({"frame": json!({"t": "env", "e": forged}).to_string()}));
    assert_eq!(bob.texts(&conv), vec!["only once"]);
    assert!(bob.events_of("undecryptable").len() >= 2);
}

#[test]
fn edits_deletes_reactions_typing_and_search() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    let id = alice.send(&conv, "see you at 6");
    let other = alice.send(&conv, "oops wrong chat");
    bob.sync();

    alice.ok("msg.edit", json!({"conv_id": conv, "id": id, "text": "see you at 7"}));
    alice.ok("msg.delete", json!({"conv_id": conv, "id": other, "for_everyone": true}));
    bob.ok("msg.react", json!({"conv_id": conv, "id": id, "emoji": "👍"}));
    // Bob cannot edit or delete Alice's message for everyone.
    assert_eq!(bob.err("msg.edit", json!({"conv_id": conv, "id": id, "text": "hacked"})), "state");
    settle(&mut [&mut alice, &mut bob]);

    let bm = bob.messages(&conv);
    assert_eq!(bm[0]["text"], "see you at 7");
    assert_eq!(bm[0]["edited"], true);
    assert_eq!(bm[1]["deleted"], true);
    assert_eq!(bm[1]["text"], "");
    let am = alice.messages(&conv);
    assert_eq!(am.len(), 2, "a direct conversation shows no membership notices");
    assert_eq!(am[0]["reactions"][&bob.user_id], json!(["👍"]));
    bob.ok("msg.react", json!({"conv_id": conv, "id": id, "emoji": "👍", "remove": true}));
    settle(&mut [&mut alice, &mut bob]);
    assert_eq!(alice.messages(&conv)[0]["reactions"], json!({}));

    // Local search finds decrypted text and never asks the server.
    let before = alice.net.sent.lock().unwrap().len();
    assert_eq!(alice.ok("msg.search", json!({"query": "AT 7"})).as_array().unwrap().len(), 1);
    assert_eq!(alice.ok("msg.search", json!({"query": "wrong chat"})).as_array().unwrap().len(), 0);
    assert_eq!(alice.net.sent.lock().unwrap().len(), before);

    // Typing reaches a connected device live and is never stored.
    alice.ok("conv.typing", json!({"conv_id": conv, "on": true}));
    assert_eq!(bob.sync(), 0, "typing must not be stored in the mailbox");
    assert!(!contains(&all_bytes(&w.data_dir()), b"typing"));
}

#[test]
fn disappearing_messages_are_deleted_on_every_device() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.ok("conv.set_disappearing", json!({"conv_id": conv, "secs": 30}));
    alice.send(&conv, "burn after reading");
    bob.sync();
    assert_eq!(bob.convs()[0]["disappear_secs"], 30);
    assert_eq!(bob.texts(&conv), vec!["burn after reading"]);
    // Alice's copy starts counting when sent; Bob's when he reads it.
    w.advance(31_000);
    alice.tick();
    bob.tick();
    assert!(alice.texts(&conv).is_empty());
    assert_eq!(bob.texts(&conv), vec!["burn after reading"]);
    bob.ok("conv.mark_read", json!({"conv_id": conv}));
    w.advance(29_000);
    bob.tick();
    assert_eq!(bob.texts(&conv).len(), 1);
    w.advance(2_000);
    bob.tick();
    assert!(bob.texts(&conv).is_empty());
    // The deletion reaches storage, not only memory.
    bob.restart(&w);
    assert!(bob.texts(&conv).is_empty());
}

#[test]
fn attachments_are_encrypted_and_tampering_is_detected() {
    let w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    let photo: Vec<u8> = (0..300_000u32).map(|i| (i.wrapping_mul(2654435761) >> 24) as u8).collect();
    let desc = alice.engine.attachment_upload(&photo, &json!({"mime": "image/jpeg", "name": "beach.jpg", "width": 4032, "height": 3024}).to_string());
    let att = serde_json::from_str::<serde_json::Value>(&desc).unwrap()["ok"].clone();
    assert_eq!(att["size"], 300_000);
    alice.ok("msg.send", json!({"conv_id": conv, "text": "", "attachments": [att]}));
    bob.sync();
    let got = bob.messages(&conv)[0]["attachments"][0].clone();
    assert_eq!(got["name"], "beach.jpg");
    assert_eq!(got["width"], 4032);
    assert_eq!(bob.engine.attachment_download(&got.to_string()).unwrap(), photo);

    // What the server stores is not the photo.
    let disk = all_bytes(&w.data_dir());
    assert!(!contains(&disk, &photo[..64]));
    assert!(!contains(&disk, b"beach.jpg"));

    // A server that alters the blob is caught.
    *bob.net.rewrite.lock().unwrap() = Some(Box::new(|req, resp| {
        if req.url.contains("/v1/blobs/") {
            let n = resp.body.len();
            resp.body[n / 2] ^= 0x01;
        }
    }));
    assert!(bob.engine.attachment_download(&got.to_string()).unwrap_err().contains("altered"));
    // A wrong key fails authentication even when the bytes are intact.
    *bob.net.rewrite.lock().unwrap() = None;
    let mut wrong = got.clone();
    wrong["key"] = json!(miisiij_proto_b64("0123456789abcdef0123456789abcdef"));
    assert!(bob.engine.attachment_download(&wrong.to_string()).is_err());
}
