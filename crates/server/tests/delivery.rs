//! Groups, `/v1/send`, mailbox, WebSocket, blobs, calls and durability.

mod common;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use common::*;
use hmac::{Hmac, Mac};
use miisiij_proto::*;
use miisiij_server::config::{LiveKitConfig, RateLimit};
use miisiij_server::{Config, TestServer};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::time::Duration;

const WAIT: Duration = Duration::from_secs(5);

async fn users(api: &Api, s: &TestServer, names: &[&str]) -> Vec<Account> {
    let code = s.invite(names.len() as u32);
    let mut out = Vec::new();
    for n in names {
        out.push(register(api, &code, n).await);
    }
    out
}

#[tokio::test(flavor = "multi_thread")]
async fn group_creation_is_idempotent_for_the_creator() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob"]).await;
    let g = hex_id();
    let r = api.post("/v1/groups", u[0].d(0).t(), json!({ "group_id": g })).await.ok();
    assert_eq!(r.status, 204);
    api.post("/v1/groups", u[0].d(0).t(), json!({ "group_id": g })).await.ok();
    api.post("/v1/groups", u[1].d(0).t(), json!({ "group_id": g })).await.expect(409, "group_exists");
    api.post("/v1/groups", u[0].d(0).t(), json!({ "group_id": "XYZ" })).await.expect(400, "bad_request");
    // Re-creating after the epoch moved changes nothing.
    send(&api, u[0].d(0), &commit_body(&g, 0, &[u[1].d(0)], &[])).await.ok();
    api.post("/v1/groups", u[0].d(0).t(), json!({ "group_id": g })).await.ok();
    send(&api, u[0].d(0), &send_body(&g, 0, "app", b"x")).await.expect(409, "epoch_conflict");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn send_rules_membership_fanout_idempotency_epoch() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let mut u = users(&api, &s, &["alice", "bob", "carol", "dave"]).await;
    let a2 = add_device(&api, &mut u[0]).await;
    let (a1, b, c, d) = (u[0].d(0).clone(), u[1].d(0).clone(), u[2].d(0).clone(), u[3].d(0).clone());
    for x in [&a1, &a2, &b, &c, &d] {
        let items = mailbox_all(&api, x).await;
        ack(&api, x, items.last().map_or(0, |e| e.seq)).await;
    }
    let g = group_with(&api, &a1, &[&a2, &b, &c]).await;
    for x in [&a2, &b, &c] {
        let items = mailbox_all(&api, x).await;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].kind, Kind::Welcome);
        assert_eq!(items[0].epoch, 1);
        assert_eq!(items[0].payload, format!("welcome-{}", x.device_id).into_bytes());
        ack(&api, x, items[0].seq).await;
    }

    // Non-member, and unknown group.
    send(&api, &d, &send_body(&g, 1, "app", b"x")).await.expect(403, "not_member");
    send(&api, &d, &send_body(&hex_id(), 0, "app", b"x")).await.expect(403, "not_member");

    // Fan-out to every other member device, not the sender.
    let body = send_body(&g, 1, "app", b"hello all");
    let first: SendResp = send(&api, &a1, &body).await.ok().json();
    assert_eq!(first.epoch, 1);
    for x in [&a2, &b, &c] {
        let items = mailbox_all(&api, x).await;
        assert_eq!(items.len(), 1, "{}", x.device_id);
        let e = &items[0];
        assert_eq!((e.kind, e.epoch, e.sender_device.as_str(), e.group_id.as_str()), (Kind::App, 1, a1.device_id.as_str(), g.as_str()));
        assert_eq!(e.payload, b"hello all");
        assert_eq!(e.ts, first.ts);
    }
    assert!(mailbox_all(&api, &a1).await.is_empty());
    assert!(mailbox_all(&api, &d).await.is_empty());

    // Retry: same response, delivered once.
    let again = send(&api, &a1, &body).await.ok();
    assert_eq!(again.json::<SendResp>().ts, first.ts);
    assert_eq!(again.json::<serde_json::Value>(), serde_json::to_value(&first).unwrap());
    assert_eq!(mailbox_all(&api, &b).await.len(), 1);
    // A different device may reuse the msg_id.
    send(&api, &b, &json!({ "msg_id": body["msg_id"], "group_id": g, "epoch": 1, "kind": "app", "payload": "eA" })).await.ok();

    // Epoch conflicts for every kind.
    let r = send(&api, &a1, &send_body(&g, 0, "app", b"stale")).await.expect(409, "epoch_conflict");
    assert_eq!(r.json::<ApiError>().current_epoch, Some(1));
    let r = send(&api, &a1, &send_body(&g, 5, "proposal", b"future")).await.expect(409, "epoch_conflict");
    assert_eq!(r.json::<ApiError>().current_epoch, Some(1));
    let r = send(&api, &a1, &commit_body(&g, 0, &[], &[&c])).await.expect(409, "epoch_conflict");
    assert_eq!(r.json::<ApiError>().current_epoch, Some(1));

    // Malformed sends.
    let mut bad = send_body(&g, 1, "commit", b"x");
    send(&api, &a1, &bad).await.expect(400, "bad_request"); // commit without metadata
    bad["kind"] = json!("welcome");
    send(&api, &a1, &bad).await.expect(400, "bad_request");
    bad = send_body(&g, 1, "app", b"");
    send(&api, &a1, &bad).await.expect(400, "bad_request");
    bad = commit_body(&g, 1, &[&d], &[&d]);
    send(&api, &a1, &bad).await.expect(400, "bad_request");
    bad = commit_body(&g, 1, &[&b], &[]);
    send(&api, &a1, &bad).await.expect(400, "bad_request"); // already a member
    let ghost = Dev { user_id: String::new(), device_id: device_id(), token: String::new() };
    send(&api, &a1, &commit_body(&g, 1, &[&ghost], &[])).await.expect(400, "bad_request");
    let r = api.raw("POST", "/v1/send", a1.t(), Some(b"{not json".to_vec()), "application/json").await;
    assert_eq!(r.status, 400);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn commit_add_and_remove_transitions() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob", "carol"]).await;
    let (a, b, c) = (u[0].d(0).clone(), u[1].d(0).clone(), u[2].d(0).clone());
    let g = group_with(&api, &a, &[&b]).await;
    let bi = mailbox_all(&api, &b).await;
    assert_eq!((bi.len(), bi[0].kind, bi[0].epoch), (1, Kind::Welcome, 1));

    // Epoch 1 -> 2: add carol, remove bob, in one commit.
    let r: SendResp = send(&api, &a, &commit_body(&g, 1, &[&c], &[&b])).await.ok().json();
    assert_eq!(r.epoch, 2);
    // Bob, removed, still receives the commit (at the pre-commit epoch).
    let bi = mailbox_all(&api, &b).await;
    assert_eq!(bi.len(), 2);
    assert_eq!((bi[1].kind, bi[1].epoch, bi[1].payload.as_slice()), (Kind::Commit, 1, &b"commit-bytes"[..]));
    // Carol gets only her Welcome, at the new epoch, not the commit.
    let ci = mailbox_all(&api, &c).await;
    assert_eq!(ci.len(), 1);
    assert_eq!((ci[0].kind, ci[0].epoch), (Kind::Welcome, 2));
    assert_eq!(ci[0].payload, format!("welcome-{}", c.device_id).into_bytes());

    // After the commit: carol receives, bob does not, bob cannot send.
    send(&api, &a, &send_body(&g, 2, "app", b"after")).await.ok();
    assert_eq!(mailbox_all(&api, &b).await.len(), 2, "nothing after the removing commit");
    let ci = mailbox_all(&api, &c).await;
    assert_eq!(ci.last().unwrap().payload, b"after");
    send(&api, &b, &send_body(&g, 2, "app", b"x")).await.expect(403, "not_member");
    // Carol can send at epoch 2 and alice receives it.
    send(&api, &c, &send_body(&g, 2, "app", b"from carol")).await.ok();
    assert_eq!(mailbox_all(&api, &a).await.last().unwrap().payload, b"from carol");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn retried_commit_gets_its_original_response_after_the_epoch_moved() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob", "carol"]).await;
    let (a, b, c) = (u[0].d(0).clone(), u[1].d(0).clone(), u[2].d(0).clone());
    let g = create_group(&api, &a).await;
    let commit = commit_body(&g, 0, &[&b], &[]);
    let first = send(&api, &a, &commit).await.ok();
    let resp: SendResp = first.json();
    assert_eq!(resp.epoch, 1);
    // The epoch moves on again.
    send(&api, &a, &commit_body(&g, 1, &[&c], &[])).await.ok();
    let retry = send(&api, &a, &commit).await;
    assert_eq!(retry.status, 200, "{}", String::from_utf8_lossy(&retry.body));
    assert_eq!(retry.body, first.body, "same body as the original");
    assert_eq!(mailbox_all(&api, &b).await.iter().filter(|e| e.kind == Kind::Welcome).count(), 1, "no second Welcome");

    // A device that was removed still gets its stored response on retry.
    let msg = send_body(&g, 2, "app", b"bob says hi");
    let orig = send(&api, &b, &msg).await.ok();
    send(&api, &a, &commit_body(&g, 2, &[], &[&b])).await.ok();
    send(&api, &b, &send_body(&g, 3, "app", b"new")).await.expect(403, "not_member");
    let retry = send(&api, &b, &msg).await;
    assert_eq!((retry.status, &retry.body), (200, &orig.body));
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn mailbox_order_paging_ack_and_gap_free_seq() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob"]).await;
    let (a, b) = (u[0].d(0).clone(), u[1].d(0).clone());
    let g = group_with(&api, &a, &[&b]).await; // bob seq 1 = Welcome
    for i in 0..24 {
        send(&api, &a, &send_body(&g, 1, "app", format!("m{i}").as_bytes())).await.ok();
    }
    let p1 = mailbox(&api, &b, 0, 10).await;
    assert!(p1.more);
    assert_eq!(p1.items.iter().map(|e| e.seq).collect::<Vec<_>>(), (1..=10).collect::<Vec<_>>());
    let p2 = mailbox(&api, &b, 10, 10).await;
    assert_eq!(p2.items.iter().map(|e| e.seq).collect::<Vec<_>>(), (11..=20).collect::<Vec<_>>());
    let p3 = mailbox(&api, &b, 20, 10).await;
    assert!(!p3.more);
    assert_eq!(p3.items.iter().map(|e| e.seq).collect::<Vec<_>>(), (21..=25).collect::<Vec<_>>());
    assert_eq!(p3.items.last().unwrap().payload, b"m23");
    // Payloads in send order.
    let all = mailbox_all(&api, &b).await;
    let texts: Vec<String> = all[1..].iter().map(|e| String::from_utf8(e.payload.clone()).unwrap()).collect();
    assert_eq!(texts, (0..24).map(|i| format!("m{i}")).collect::<Vec<_>>());
    // Default and maximum page sizes.
    let r: MailboxResp = api.get("/v1/mailbox", b.t()).await.ok().json();
    assert_eq!(r.items.len(), 25);
    api.get("/v1/mailbox?limit=100000", b.t()).await.ok();
    api.get("/v1/mailbox?after=-1", b.t()).await.expect(400, "bad_request");

    // Ack deletes up to and including; crash-redelivery semantics.
    ack(&api, &b, 10).await;
    let r = mailbox(&api, &b, 0, 500).await;
    assert_eq!(r.items.first().unwrap().seq, 11);
    ack(&api, &b, 25).await;
    assert!(mailbox(&api, &b, 0, 500).await.items.is_empty());
    // Numbering continues without gaps after acks.
    send(&api, &a, &send_body(&g, 1, "app", b"next")).await.ok();
    assert_eq!(mailbox(&api, &b, 0, 500).await.items[0].seq, 26);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn websocket_delivery_and_ephemeral_items() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob", "carol"]).await;
    let (a, b, c) = (u[0].d(0).clone(), u[1].d(0).clone(), u[2].d(0).clone());
    let g = group_with(&api, &a, &[&b, &c]).await;
    let mut ws1 = ws_connect(&s.ws_url(), &b.token).await;
    // Second socket for the same device, authenticated by query string.
    let (mut ws2, _) = tokio_tungstenite::connect_async(format!("{}?token={}", s.ws_url(), b.token)).await.unwrap();
    assert!(matches!(next_frame(&mut ws2, WAIT).await, Some(ServerFrame::Hello { .. })));

    send(&api, &a, &send_body(&g, 1, "app", b"stored")).await.ok();
    for ws in [&mut ws1, &mut ws2] {
        let e = next_env(ws, WAIT).await.expect("env");
        assert_eq!((e.seq, e.ephemeral, e.payload.as_slice()), (2, false, &b"stored"[..]));
    }
    let stored = mailbox_all(&api, &b).await;
    assert_eq!(stored.last().unwrap().seq, 2);

    // Ephemeral: delivered to open sockets with seq 0, never stored; carol
    // (offline) never sees it.
    let mut eph = send_body(&g, 1, "app", b"typing");
    eph["ephemeral"] = json!(true);
    let r: SendResp = send(&api, &a, &eph).await.ok().json();
    assert_eq!(r.epoch, 1);
    for ws in [&mut ws1, &mut ws2] {
        let e = next_env(ws, WAIT).await.expect("ephemeral env");
        assert_eq!((e.seq, e.ephemeral, e.payload.as_slice()), (0, true, &b"typing"[..]));
    }
    assert_eq!(mailbox_all(&api, &b).await.len(), stored.len(), "ephemeral not stored");
    assert!(mailbox_all(&api, &c).await.iter().all(|e| e.payload != b"typing"));
    // Ephemeral sends are still epoch-checked.
    let mut eph = send_body(&g, 0, "app", b"typing");
    eph["ephemeral"] = json!(true);
    send(&api, &a, &eph).await.expect(409, "epoch_conflict");

    // Ping -> Pong.
    ws_ping(&mut ws1).await;
    assert!(matches!(next_frame(&mut ws1, WAIT).await, Some(ServerFrame::Pong)));

    // Bad token: the upgrade is refused.
    let err = tokio_tungstenite::connect_async(format!("{}?token=nope", s.ws_url())).await.unwrap_err();
    assert!(err.to_string().contains("401"), "{err}");

    // Graceful stop closes the sockets.
    s.stop();
    assert!(next_frame(&mut ws1, WAIT).await.is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn blobs_limit_auth_and_round_trip() {
    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.max_blob_bytes = 256 * 1024;
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert_eq!(info.max_blob_bytes, 256 * 1024);
    let u = users(&api, &s, &["alice", "bob"]).await;
    let data = rand_bytes(256 * 1024);
    let r: BlobResp = api.raw("POST", "/v1/blobs", u[0].d(0).t(), Some(data.clone()), "application/octet-stream").await.ok().json();
    assert!(miisiij_proto::identity::is_hex_id(&r.blob_id));
    assert!(r.expires_at >= now() + 30 * 86400 - 5);
    let got = api.get(&format!("/v1/blobs/{}", r.blob_id), u[1].d(0).t()).await.ok();
    assert_eq!(got.body, data);
    assert!(s.data_dir.join("blobs").join(&r.blob_id[..2]).join(&r.blob_id).is_file(), "stored on disk, not in SQLite");
    api.raw("POST", "/v1/blobs", u[0].d(0).t(), Some(rand_bytes(256 * 1024 + 1)), "application/octet-stream")
        .await
        .expect(413, "too_large");
    api.raw("POST", "/v1/blobs", None, Some(rand_bytes(10)), "application/octet-stream").await.expect(401, "unauthorized");
    api.get(&format!("/v1/blobs/{}", r.blob_id), None).await.expect(401, "unauthorized");
    api.get(&format!("/v1/blobs/{}", hex_id()), u[1].d(0).t()).await.expect(404, "not_found");
    api.raw("POST", "/v1/blobs", u[0].d(0).t(), Some(vec![]), "application/octet-stream").await.expect(400, "bad_request");
    // A refused upload leaves no temp file behind.
    let tmp: Vec<_> = std::fs::read_dir(s.data_dir.join("blobs/tmp")).unwrap().collect();
    assert!(tmp.is_empty());
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn call_tokens_are_valid_livekit_jwts() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice"]).await;
    let g = create_group(&api, u[0].d(0)).await;
    api.post("/v1/calls/join", u[0].d(0).t(), json!({ "group_id": g, "call_id": hex_id() })).await.expect(404, "not_found");
    s.stop();

    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.livekit = Some(LiveKitConfig { url: "wss://lk.example".into(), api_key: "APIkey1".into(), api_secret: "lk-secret-value".into() });
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert!(info.calls_enabled);
    let u = users(&api, &s, &["alice", "bob"]).await;
    let g = create_group(&api, u[0].d(0)).await;
    let call = hex_id();
    api.post("/v1/calls/join", u[1].d(0).t(), json!({ "group_id": g, "call_id": call })).await.expect(403, "not_member");
    api.post("/v1/calls/join", u[0].d(0).t(), json!({ "group_id": g, "call_id": "short" })).await.expect(400, "bad_request");
    let t0 = now();
    let r: CallJoinResp = api.post("/v1/calls/join", u[0].d(0).t(), json!({ "group_id": g, "call_id": call })).await.ok().json();
    let expected_room = hex::encode(Sha256::digest(format!("{g}/{call}").as_bytes()))[..32].to_string();
    assert_eq!(r.room, expected_room);
    assert_eq!(r.url, "wss://lk.example");
    assert_eq!(r.identity, format!("{}:{}", u[0].user_id, u[0].d(0).device_id));

    let parts: Vec<&str> = r.token.split('.').collect();
    assert_eq!(parts.len(), 3);
    let mut mac = Hmac::<Sha256>::new_from_slice(b"lk-secret-value").unwrap();
    mac.update(format!("{}.{}", parts[0], parts[1]).as_bytes());
    mac.verify_slice(&URL_SAFE_NO_PAD.decode(parts[2]).unwrap()).expect("HS256 signature verifies");
    let header: serde_json::Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[0]).unwrap()).unwrap();
    assert_eq!(header["alg"], "HS256");
    let c: serde_json::Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(parts[1]).unwrap()).unwrap();
    assert_eq!(c["iss"], "APIkey1");
    assert_eq!(c["sub"], r.identity.as_str());
    let nbf = c["nbf"].as_u64().unwrap();
    assert!(nbf >= t0 && nbf <= now());
    assert_eq!(c["exp"].as_u64().unwrap(), nbf + 6 * 3600);
    assert_eq!(
        c["video"],
        json!({ "room": expected_room, "roomJoin": true, "canPublish": true, "canSubscribe": true, "canPublishData": true })
    );
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn state_survives_a_restart() {
    let s = TestServer::start();
    let dir = s.data_dir.clone();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice", "bob"]).await;
    let (a, b) = (u[0].d(0).clone(), u[1].d(0).clone());
    let g = group_with(&api, &a, &[&b]).await;
    let msg = send_body(&g, 1, "app", b"before restart");
    let orig = send(&api, &a, &msg).await.ok();
    for i in 0..5 {
        send(&api, &a, &send_body(&g, 1, "app", format!("x{i}").as_bytes())).await.ok();
    }
    ack(&api, &b, 1).await; // Welcome acked, 6 app items unacked
    let blob: BlobResp = api.raw("POST", "/v1/blobs", a.t(), Some(b"blob bytes".to_vec()), "application/octet-stream").await.ok().json();
    s.stop();

    let s = TestServer::start_in(dir);
    let api = Api::new(&s.base_url);
    let items = mailbox_all(&api, &b).await;
    assert_eq!(items.iter().map(|e| e.seq).collect::<Vec<_>>(), (2..=7).collect::<Vec<_>>());
    assert_eq!(items[0].payload, b"before restart");
    let r = send(&api, &a, &send_body(&g, 0, "app", b"stale")).await.expect(409, "epoch_conflict");
    assert_eq!(r.json::<ApiError>().current_epoch, Some(1));
    let retry = send(&api, &a, &msg).await.ok();
    assert_eq!(retry.body, orig.body, "idempotency record survived");
    assert_eq!(mailbox_all(&api, &b).await.len(), 6, "retry not delivered again");
    send(&api, &a, &send_body(&g, 1, "app", b"after")).await.ok();
    assert_eq!(mailbox_all(&api, &b).await.last().unwrap().seq, 8, "seq continues");
    assert_eq!(api.get(&format!("/v1/blobs/{}", blob.blob_id), b.t()).await.ok().body, b"blob bytes");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrent_commits_exactly_one_wins() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let names: Vec<String> = (0..8).map(|i| format!("racer{i}")).collect();
    let refs: Vec<&str> = names.iter().map(String::as_str).collect();
    let u = users(&api, &s, &refs).await;
    let extra = users(&api, &s, &["newbie"]).await;
    let devs: Vec<Dev> = u.iter().map(|a| a.d(0).clone()).collect();
    let others: Vec<&Dev> = devs[1..].iter().collect();
    let g = group_with(&api, &devs[0], &others).await;
    for round in 0..5u64 {
        let epoch = 1 + round;
        let mut tasks = Vec::new();
        for d in &devs {
            let api = api.clone();
            let d = d.clone();
            let body = if round == 0 { commit_body(&g, epoch, &[extra[0].d(0)], &[]) } else { commit_body(&g, epoch, &[], &[]) };
            tasks.push(tokio::spawn(async move { send(&api, &d, &body).await }));
        }
        let mut wins = 0;
        for t in tasks {
            let r = t.await.unwrap();
            match r.status {
                200 => {
                    wins += 1;
                    assert_eq!(r.json::<SendResp>().epoch, epoch + 1);
                }
                409 => {
                    assert_eq!(r.code(), "epoch_conflict");
                    assert_eq!(r.json::<ApiError>().current_epoch, Some(epoch + 1));
                }
                other => panic!("unexpected {other}"),
            }
        }
        assert_eq!(wins, 1, "round {round}");
    }
    // Exactly one Welcome for the device added in the race.
    let w = mailbox_all(&api, extra[0].d(0)).await;
    assert_eq!(w.iter().filter(|e| e.kind == Kind::Welcome).count(), 1);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_thousand_messages_without_loss_or_duplication() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["s_one", "s_two", "r_http", "r_ws"]).await;
    let d: Vec<Dev> = u.iter().map(|a| a.d(0).clone()).collect();
    let g = group_with(&api, &d[0], &[&d[1], &d[2], &d[3]]).await;
    let mut ws = ws_connect(&s.ws_url(), &d[3].token).await;
    let mut tasks = Vec::new();
    for (sender, tag) in [(d[0].clone(), "A"), (d[1].clone(), "B")] {
        for lane in 0..4 {
            let api = api.clone();
            let sender = sender.clone();
            let g = g.clone();
            tasks.push(tokio::spawn(async move {
                for i in 0..125 {
                    let body = send_body(&g, 1, "app", format!("{tag}-{lane}-{i}").as_bytes());
                    send(&api, &sender, &body).await.ok();
                }
            }));
        }
    }
    let mut live = Vec::new();
    while live.len() < 1000 {
        match next_env(&mut ws, Duration::from_secs(20)).await {
            Some(e) => live.push(e),
            None => panic!("socket went quiet after {} items", live.len()),
        }
    }
    for t in tasks {
        t.await.unwrap();
    }
    let expected: HashSet<String> =
        ["A", "B"].iter().flat_map(|t| (0..4).flat_map(move |l| (0..125).map(move |i| format!("{t}-{l}-{i}")))).collect();
    assert_eq!(expected.len(), 1000);

    // The socket saw every message once, in seq order.
    let seqs: Vec<u64> = live.iter().map(|e| e.seq).collect();
    assert_eq!(seqs, (2..=1001).collect::<Vec<_>>(), "socket order is seq order, gap-free");
    let got: HashSet<String> = live.iter().map(|e| String::from_utf8(e.payload.clone()).unwrap()).collect();
    assert_eq!(got, expected);

    // Each mailbox holds every message from the other senders exactly once.
    for (i, dev) in d.iter().enumerate() {
        let items: Vec<Envelope> = mailbox_all(&api, dev).await.into_iter().filter(|e| e.kind == Kind::App).collect();
        let want: HashSet<String> = expected
            .iter()
            .filter(|m| !(i == 0 && m.starts_with('A')) && !(i == 1 && m.starts_with('B')))
            .cloned()
            .collect();
        let have: Vec<String> = items.iter().map(|e| String::from_utf8(e.payload.clone()).unwrap()).collect();
        assert_eq!(have.len(), want.len(), "device {i}");
        assert_eq!(have.into_iter().collect::<HashSet<_>>(), want, "device {i}");
        let seqs: Vec<u64> = items.iter().map(|e| e.seq).collect();
        assert!(seqs.windows(2).all(|w| w[1] == w[0] + 1), "gap-free for device {i}");
    }
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn body_limits_on_json_routes() {
    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.rate_device = RateLimit { burst: 10_000, per_sec: 10_000.0 };
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    let u = users(&api, &s, &["alice"]).await;
    // The server refuses an oversized body as soon as it sees it is too
    // large. A client that is still sending may see either the 413 answer
    // or the connection being closed on it; both mean "refused".
    async fn refused(api: &Api, method: &str, path: &str, token: Option<&str>, body: Vec<u8>) {
        let m = reqwest::Method::from_bytes(method.as_bytes()).unwrap();
        let mut rb = api.http.request(m, format!("{}{}", api.base, path)).header("content-type", "application/json").body(body);
        if let Some(t) = token {
            rb = rb.bearer_auth(t);
        }
        match rb.send().await {
            Ok(r) => {
                assert_eq!(r.status().as_u16(), 413);
                let body: serde_json::Value = r.json().await.unwrap();
                assert_eq!(body["code"], "too_large");
            }
            Err(e) => assert!(e.is_request() || e.is_body() || e.is_connect(), "unexpected failure: {e}"),
        }
    }
    let big = vec![b' '; 2 * 1024 * 1024];
    refused(&api, "PUT", "/v1/profile", u[0].d(0).t(), big.clone()).await;
    refused(&api, "POST", "/v1/mailbox/ack", u[0].d(0).t(), big).await;
    refused(&api, "POST", "/v1/send", u[0].d(0).t(), vec![b' '; 9 * 1024 * 1024]).await;
    // A body just under the limit is still read and answered normally.
    api.raw("PUT", "/v1/profile", u[0].d(0).t(), Some(br#"{"display_name":"Still Alice"}"#.to_vec()), "application/json").await.ok();
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn attachment_storage_has_a_total_limit() {
    let dir = std::env::temp_dir().join(format!("miisiij-quota-{}-{}", std::process::id(), hex_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let mut config = miisiij_server::Config::for_data_dir(&dir);
    config.blob_quota_bytes = 1000;
    let s = miisiij_server::TestServer::start_with(config);
    let api = Api::new(&s.base_url);
    let a = register(&api, &s.invite(1), "quota_user").await;
    let up = |n: usize| api.raw("POST", "/v1/blobs", a.d(0).t(), Some(vec![7u8; n]), "application/octet-stream");
    up(600).await.ok();
    up(600).await.expect(507, "storage_full");
    up(300).await.ok();
    up(200).await.expect(507, "storage_full");
}
