//! Invitations, registration, devices, users, key packages, link, backup,
//! push, diagnostics, auth on every route, revocation, account deletion,
//! admin, static web, CORS and rate limits.

mod common;

use common::*;
use miisiij_proto::*;
use miisiij_server::config::RateLimit;
use miisiij_server::{Config, TestServer};
use serde_json::json;
use std::time::Duration;

fn api(s: &TestServer) -> Api {
    Api::new(&s.base_url)
}

#[tokio::test(flavor = "multi_thread")]
async fn invitation_lifecycle_and_exhaustion() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let info: InviteInfo = api.get(&format!("/v1/invites/{code}"), None).await.ok().json();
    assert!(info.valid && info.inviter.is_none());
    // Reading does not consume.
    let info: InviteInfo = api.get(&format!("/v1/invites/{code}"), None).await.ok().json();
    assert!(info.valid);
    let alice = register(&api, &code, "alice").await;
    register(&api, &code, "bob").await;
    try_register(&api, &code, "carol", &new_key(), &device_id()).await.expect(410, "invite_invalid");
    let info: InviteInfo = api.get(&format!("/v1/invites/{code}"), None).await.ok().json();
    assert!(!info.valid);
    let info: InviteInfo = api.get("/v1/invites/doesnotexist", None).await.ok().json();
    assert!(!info.valid);
    try_register(&api, "doesnotexist", "carol", &new_key(), &device_id()).await.expect(410, "invite_invalid");

    // A user's invitation names the inviter.
    let r: CreateInviteResp = api.post("/v1/invites", alice.d(0).t(), json!({})).await.ok().json();
    assert!(r.expires_at > now() + 6 * 86400);
    let info: InviteInfo = api.get(&format!("/v1/invites/{}", r.code), None).await.ok().json();
    let inviter = info.inviter.unwrap();
    assert_eq!((inviter.user_id.as_str(), inviter.username.as_str()), (alice.user_id.as_str(), "alice"));
    register(&api, &r.code, "carol").await;
    api.post("/v1/invites", alice.d(0).t(), json!({ "max_uses": 0 })).await.expect(400, "bad_request");
    api.post("/v1/invites", alice.d(0).t(), json!({ "expires_in": 10 })).await.expect(400, "bad_request");

    // An expired invitation is invalid.
    let r: CreateInviteResp = api.post("/v1/invites", alice.d(0).t(), json!({ "expires_in": 60 })).await.ok().json();
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    conn.execute("UPDATE invites SET expires_at = 1 WHERE inviter IS NOT NULL AND uses = 0", []).unwrap();
    let info: InviteInfo = api.get(&format!("/v1/invites/{}", r.code), None).await.ok().json();
    assert!(!info.valid);
    try_register(&api, &r.code, "dave", &new_key(), &device_id()).await.expect(410, "invite_invalid");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn username_rules_and_uniqueness() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(10);
    for bad in ["ab", "Alice", "a-b", "has space", "abcdefghijklmnopqrstuvwxy", "ünï"] {
        try_register(&api, &code, bad, &new_key(), &device_id()).await.expect(400, "bad_request");
    }
    register(&api, &code, "abc_123").await;
    register(&api, &code, "abcdefghijklmnopqrstuvwx").await;
    try_register(&api, &code, "abc_123", &new_key(), &device_id()).await.expect(409, "username_taken");
    // Failed attempts did not consume uses: 8 remain.
    let one = s.invite(1);
    try_register(&api, &one, "abc_123", &new_key(), &device_id()).await.expect(409, "username_taken");
    register(&api, &one, "fresh").await;
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn certificate_checks() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(10);
    let aik = new_key();

    // Wrong user id.
    let mut c = cert(&aik, &device_id(), now());
    c.user_id = miisiij_proto::identity::user_id_from_aik(new_key().verifying_key().as_bytes());
    let req = json!({ "invite": code, "username": "x_one", "display_name": "", "cert": c, "key_packages": [] });
    api.post("/v1/register", None, req).await.expect(400, "bad_request");
    // Bad signature.
    let mut c = cert(&aik, &device_id(), now());
    c.aik_sig[0] ^= 1;
    let req = json!({ "invite": code, "username": "x_two", "display_name": "", "cert": c, "key_packages": [] });
    api.post("/v1/register", None, req).await.expect(400, "bad_request");

    let mut alice = register(&api, &code, "alice").await;
    // Reused device id at registration (another account).
    try_register(&api, &code, "bobby", &new_key(), &alice.d(0).device_id.clone()).await.expect(409, "device_exists");
    // Same identity key cannot register twice.
    try_register(&api, &code, "alice2", &alice.aik, &device_id()).await.expect(403, "forbidden");

    // Add device: stale, future, bad signature, unknown user, reused id.
    try_add_device(&api, cert(&alice.aik, &device_id(), now() - 700)).await.expect(403, "forbidden");
    try_add_device(&api, cert(&alice.aik, &device_id(), now() + 700)).await.expect(403, "forbidden");
    let mut c = cert(&alice.aik, &device_id(), now());
    c.aik_sig[5] ^= 0x40;
    try_add_device(&api, c).await.expect(400, "bad_request");
    try_add_device(&api, cert(&new_key(), &device_id(), now())).await.expect(404, "not_found");
    try_add_device(&api, cert(&alice.aik, &alice.d(0).device_id, now())).await.expect(409, "device_exists");
    let d2 = add_device(&api, &mut alice).await;
    let info: UserInfo = api.get("/v1/devices", d2.t()).await.ok().json();
    assert_eq!(info.devices.len(), 2);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn every_authenticated_route_rejects_missing_wrong_and_revoked_tokens() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(1);
    let mut alice = register(&api, &code, "alice").await;
    let d2 = add_device(&api, &mut alice).await;
    api.call("DELETE", &format!("/v1/devices/{}", d2.device_id), alice.d(0).t(), Some(serde_json::to_value(revocation(&alice.aik, &d2.device_id)).unwrap()))
        .await
        .ok();
    let uid = &alice.user_id;
    let routes: Vec<(&str, String)> = vec![
        ("POST", "/v1/invites".into()),
        ("GET", format!("/v1/users/{uid}")),
        ("GET", "/v1/users/lookup?username=alice".into()),
        ("PUT", "/v1/profile".into()),
        ("GET", "/v1/devices".into()),
        ("DELETE", format!("/v1/devices/{}", alice.d(0).device_id)),
        ("POST", "/v1/keypackages".into()),
        ("GET", "/v1/keypackages/count".into()),
        ("POST", "/v1/keypackages/claim".into()),
        ("PUT", format!("/v1/link/{}", hex_id())),
        ("PUT", "/v1/backup".into()),
        ("PUT", "/v1/archive".into()),
        ("GET", "/v1/archive".into()),
        ("GET", "/v1/archive/info".into()),
        ("DELETE", "/v1/archive".into()),
        ("POST", "/v1/groups".into()),
        ("POST", "/v1/send".into()),
        ("GET", "/v1/mailbox".into()),
        ("POST", "/v1/mailbox/ack".into()),
        ("GET", "/v1/ws".into()),
        ("POST", "/v1/blobs".into()),
        ("GET", format!("/v1/blobs/{}", hex_id())),
        ("POST", "/v1/calls/join".into()),
        ("PUT", "/v1/push".into()),
        ("DELETE", "/v1/account".into()),
        ("POST", "/v1/diagnostics".into()),
        ("GET", "/v1/diagnostics".into()),
        ("DELETE", "/v1/diagnostics".into()),
    ];
    let wrong = b64::encode(&rand_bytes(32));
    for (m, p) in &routes {
        for (label, tok) in [("missing", None), ("wrong", Some(wrong.as_str())), ("revoked", Some(d2.token.as_str()))] {
            let r = api.raw(m, p, tok, Some(b"{}".to_vec()), "application/json").await;
            assert_eq!(r.status, 401, "{m} {p} with {label} token: {}", String::from_utf8_lossy(&r.body));
            assert_eq!(r.code(), "unauthorized");
        }
    }
    // The live token still works.
    api.get("/v1/devices", alice.d(0).t()).await.ok();
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn users_profile_and_lookup() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let alice = register(&api, &code, "alice").await;
    let bob = register(&api, &code, "bob").await;
    let by_id: UserInfo = api.get(&format!("/v1/users/{}", alice.user_id), bob.d(0).t()).await.ok().json();
    let by_name: UserInfo = api.get("/v1/users/lookup?username=alice", bob.d(0).t()).await.ok().json();
    assert_eq!(by_id, by_name);
    assert_eq!(by_id.aik_pub, alice.aik.verifying_key().to_bytes().to_vec());
    assert_eq!(by_id.devices.len(), 1);
    assert!(miisiij_proto::identity::verify_cert(&by_id.devices[0]));
    api.get("/v1/users/lookup?username=nobody", bob.d(0).t()).await.expect(404, "not_found");
    api.get(&format!("/v1/users/u{}", "a".repeat(26)), bob.d(0).t()).await.expect(404, "not_found");
    api.call("PUT", "/v1/profile", alice.d(0).t(), Some(json!({ "display_name": "Alice A." }))).await.ok();
    let me: UserInfo = api.get("/v1/devices", alice.d(0).t()).await.ok().json();
    assert_eq!(me.display_name, "Alice A.");
    api.call("PUT", "/v1/profile", alice.d(0).t(), Some(json!({ "display_name": "x".repeat(65) })))
        .await
        .expect(400, "bad_request");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn key_package_claim_semantics() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let alice = register(&api, &code, "alice").await; // uploaded kp(1) one-time, kp(2) last resort
    let bob = register(&api, &code, "bob").await;
    let a = alice.d(0);
    let c: KeyPackageCount = api.get("/v1/keypackages/count", a.t()).await.ok().json();
    assert_eq!((c.one_time, c.last_resort), (1, true));
    let up = UploadKeyPackagesReq { key_packages: vec![kp(3, false), kp(4, false)] };
    let c: KeyPackageCount = api.post("/v1/keypackages", a.t(), serde_json::to_value(up).unwrap()).await.ok().json();
    assert_eq!((c.one_time, c.last_resort), (3, true));

    let claim = |ids: Vec<String>| {
        let api = api.clone();
        let t = bob.d(0).token.clone();
        async move {
            let r: ClaimKeyPackagesResp =
                api.post("/v1/keypackages/claim", Some(&t), json!({ "device_ids": ids })).await.ok().json();
            r.key_packages
        }
    };
    let unknown = device_id();
    let mut got = Vec::new();
    for _ in 0..3 {
        let r = claim(vec![a.device_id.clone(), unknown.clone()]).await;
        assert_eq!(r.len(), 1, "unknown device is simply absent");
        got.push(r[0].kp[0]);
    }
    assert_eq!(got, vec![1, 3, 4], "one-time packages in upload order, each once");
    // Only the last-resort package is left; it is returned and kept.
    for _ in 0..2 {
        let r = claim(vec![a.device_id.clone()]).await;
        assert_eq!(r[0].kp, vec![2u8; 40]);
    }
    let c: KeyPackageCount = api.get("/v1/keypackages/count", a.t()).await.ok().json();
    assert_eq!((c.one_time, c.last_resort), (0, true));
    // A new last-resort package replaces the old one.
    let up = UploadKeyPackagesReq { key_packages: vec![kp(7, true)] };
    api.post("/v1/keypackages", a.t(), serde_json::to_value(up).unwrap()).await.ok();
    assert_eq!(claim(vec![a.device_id.clone()]).await[0].kp, vec![7u8; 40]);
    let c: KeyPackageCount = api.get("/v1/keypackages/count", a.t()).await.ok().json();
    assert_eq!((c.one_time, c.last_resort), (0, true));
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn link_blob_is_read_once() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let alice = register(&api, &code, "alice").await;
    let bob = register(&api, &code, "bob").await;
    let link = hex_id();
    api.get(&format!("/v1/link/{link}"), None).await.expect(404, "not_found");
    let sealed = rand_bytes(300);
    let body = serde_json::to_value(LinkBlob { sealed: sealed.clone() }).unwrap();
    api.call("PUT", &format!("/v1/link/{link}"), alice.d(0).t(), Some(body.clone())).await.ok();
    // The same device may retry; another device may not take the id.
    api.call("PUT", &format!("/v1/link/{link}"), alice.d(0).t(), Some(body.clone())).await.ok();
    api.call("PUT", &format!("/v1/link/{link}"), bob.d(0).t(), Some(body.clone())).await.expect(403, "forbidden");
    let got: LinkBlob = api.get(&format!("/v1/link/{link}"), None).await.ok().json();
    assert_eq!(got.sealed, sealed);
    api.get(&format!("/v1/link/{link}"), None).await.expect(404, "not_found");
    api.call("PUT", "/v1/link/nothex", alice.d(0).t(), Some(body)).await.expect(400, "bad_request");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn recovery_blob_round_trip() {
    let s = TestServer::start();
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;
    let path = format!("/v1/backup/{}", alice.user_id);
    api.get(&path, None).await.expect(404, "not_found");
    let data = rand_bytes(4096);
    api.raw("PUT", "/v1/backup", alice.d(0).t(), Some(data.clone()), "application/octet-stream").await.ok();
    assert_eq!(api.get(&path, None).await.ok().body, data);
    let data2 = rand_bytes(1024 * 1024);
    api.raw("PUT", "/v1/backup", alice.d(0).t(), Some(data2.clone()), "application/octet-stream").await.ok();
    assert_eq!(api.get(&path, None).await.ok().body, data2, "replaced");
    api.raw("PUT", "/v1/backup", alice.d(0).t(), Some(rand_bytes(1024 * 1024 + 1)), "application/octet-stream")
        .await
        .expect(413, "too_large");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn adding_a_device_notifies_own_devices_and_group_peers() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(3);
    let mut alice = register(&api, &code, "alice").await;
    let a2 = add_device(&api, &mut alice).await;
    let bob = register(&api, &code, "bob").await;
    let carol = register(&api, &code, "carol").await;
    // a2 learns of nothing yet; a1 learned a2 registered even with no group.
    let a1_items = mailbox_all(&api, alice.d(0)).await;
    assert_eq!(a1_items.len(), 1);
    group_with(&api, alice.d(0), &[bob.d(0)]).await;
    for d in [alice.d(0), &a2, bob.d(0)] {
        let items = mailbox_all(&api, d).await;
        ack(&api, d, items.last().map_or(0, |e| e.seq)).await;
    }
    let a3 = add_device(&api, &mut alice).await;
    for d in [alice.d(0), &a2, bob.d(0)] {
        let items = mailbox_all(&api, d).await;
        assert_eq!(items.len(), 1, "one notice for {}", d.device_id);
        let e = &items[0];
        assert_eq!((e.group_id.as_str(), e.sender_device.as_str(), e.epoch), ("", "", 0));
        match notice_for(e) {
            Notice::DevicesChanged { user_id } => assert_eq!(user_id, alice.user_id),
        }
        assert_eq!(e.payload, serde_json::to_vec(&Notice::DevicesChanged { user_id: alice.user_id.clone() }).unwrap());
    }
    assert!(mailbox_all(&api, &a3).await.is_empty(), "the new device gets no notice about itself");
    assert!(mailbox_all(&api, carol.d(0)).await.is_empty(), "unrelated users learn nothing");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn revocation_side_effects() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(3);
    let mut alice = register(&api, &code, "alice").await;
    let a2 = add_device(&api, &mut alice).await;
    let bob = register(&api, &code, "bob").await;
    let carol = register(&api, &code, "carol").await;
    let g = group_with(&api, alice.d(0), &[&a2, bob.d(0)]).await;
    api.call("PUT", "/v1/push", a2.t(), Some(json!({ "platform": "ios", "apns_token": "abcd", "bundle_id": "x.y" }))).await.ok();
    for d in [alice.d(0), &a2, bob.d(0)] {
        let items = mailbox_all(&api, d).await;
        ack(&api, d, items.last().map_or(0, |e| e.seq)).await;
    }
    let mut a2_ws = ws_connect(&s.ws_url(), &a2.token).await;

    let rev = revocation(&alice.aik, &a2.device_id);
    // Wrong signer, wrong user, mismatched path.
    let fake = revocation(&new_key(), &a2.device_id);
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), alice.d(0).t(), Some(serde_json::to_value(&fake).unwrap()))
        .await
        .expect(403, "forbidden");
    let mut bad = rev.clone();
    bad.aik_sig[0] ^= 1;
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), alice.d(0).t(), Some(serde_json::to_value(&bad).unwrap()))
        .await
        .expect(400, "bad_request");
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), bob.d(0).t(), Some(serde_json::to_value(&rev).unwrap()))
        .await
        .expect(403, "forbidden");
    api.call("DELETE", &format!("/v1/devices/{}", alice.d(0).device_id), alice.d(0).t(), Some(serde_json::to_value(&rev).unwrap()))
        .await
        .expect(400, "bad_request");

    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), alice.d(0).t(), Some(serde_json::to_value(&rev).unwrap()))
        .await
        .ok();
    // Idempotent.
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), alice.d(0).t(), Some(serde_json::to_value(&rev).unwrap()))
        .await
        .ok();

    // Token gone, socket closed.
    api.get("/v1/devices", a2.t()).await.expect(401, "unauthorized");
    assert!(next_frame(&mut a2_ws, Duration::from_secs(5)).await.is_none(), "revoked socket is closed");
    // Notices to every device that shared a group, not to unrelated users.
    for d in [alice.d(0), bob.d(0)] {
        let items = mailbox_all(&api, d).await;
        assert_eq!(items.len(), 1);
        match notice_for(&items[0]) {
            Notice::DevicesChanged { user_id } => assert_eq!(user_id, alice.user_id),
        }
    }
    assert!(mailbox_all(&api, carol.d(0)).await.is_empty());
    // Removed from routing: a send reaches bob only.
    let items_before = mailbox_all(&api, bob.d(0)).await.len();
    send(&api, alice.d(0), &send_body(&g, 1, "app", b"after-revoke")).await.ok();
    assert_eq!(mailbox_all(&api, bob.d(0)).await.len(), items_before + 1);
    // Key packages gone.
    let r: ClaimKeyPackagesResp =
        api.post("/v1/keypackages/claim", bob.d(0).t(), json!({ "device_ids": [a2.device_id] })).await.ok().json();
    assert!(r.key_packages.is_empty());
    // Push token, mailbox gone.
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    for table in ["push_tokens", "mailbox", "key_packages", "group_members"] {
        let n: i64 = conn
            .query_row(&format!("SELECT COUNT(*) FROM {table} WHERE device_id = ?1"), [&a2.device_id], |r| r.get(0))
            .unwrap();
        assert_eq!(n, 0, "{table}");
    }
    // Revocation stored unchanged; device listed under revoked only.
    let info: UserInfo = api.get(&format!("/v1/users/{}", alice.user_id), bob.d(0).t()).await.ok().json();
    assert_eq!(info.devices.len(), 1);
    assert_eq!(info.revoked, vec![rev.clone()]);
    assert!(miisiij_proto::identity::verify_revocation(&info.revoked[0], &info.aik_pub));
    // The device id is never reused.
    try_add_device(&api, cert(&alice.aik, &a2.device_id, now())).await.expect(409, "device_exists");
    // A removing commit for the already-unrouted device still succeeds.
    send(&api, alice.d(0), &commit_body(&g, 1, &[], &[&a2])).await.ok();
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn account_deletion() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(3);
    let mut alice = register(&api, &code, "alice").await;
    let a2 = add_device(&api, &mut alice).await;
    let bob = register(&api, &code, "bob").await;
    group_with(&api, alice.d(0), &[bob.d(0)]).await;
    let items = mailbox_all(&api, bob.d(0)).await;
    ack(&api, bob.d(0), items.last().unwrap().seq).await;
    api.raw("PUT", "/v1/backup", a2.t(), Some(vec![1, 2, 3]), "application/octet-stream").await.ok();
    api.call("DELETE", "/v1/account", alice.d(0).t(), None).await.ok();
    for d in [alice.d(0), &a2] {
        api.get("/v1/devices", d.t()).await.expect(401, "unauthorized");
    }
    api.get(&format!("/v1/users/{}", alice.user_id), bob.d(0).t()).await.expect(404, "not_found");
    api.get(&format!("/v1/backup/{}", alice.user_id), None).await.expect(404, "not_found");
    let items = mailbox_all(&api, bob.d(0)).await;
    assert_eq!(items.len(), 1);
    assert!(matches!(notice_for(&items[0]), Notice::DevicesChanged { ref user_id } if *user_id == alice.user_id));
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    for table in ["devices", "revocations", "backups"] {
        let n: i64 = conn.query_row(&format!("SELECT COUNT(*) FROM {table} WHERE user_id = ?1"), [&alice.user_id], |r| r.get(0)).unwrap();
        assert_eq!(n, 0, "{table}");
    }
    // The username is free again; device ids are still never reused.
    register(&api, &code, "alice").await;
    try_register(&api, &s.invite(1), "alice_again", &new_key(), &a2.device_id).await.expect(409, "device_exists");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn push_registration_and_info() {
    let s = TestServer::start();
    let api = api(&s);
    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert_eq!(info.protocol, PROTOCOL_VERSION);
    assert_eq!(info.max_blob_bytes, 104_857_600);
    assert!(!info.calls_enabled && !info.push.apns && !info.push.fcm);
    assert_eq!(api.get("/healthz", None).await.ok().body, b"ok");
    let alice = register(&api, &s.invite(1), "alice").await;
    let t = alice.d(0).t();
    api.call("PUT", "/v1/push", t, Some(json!({ "platform": "ios", "environment": "development", "apns_token": "ABCDEF0123", "apns_voip_token": "00ff", "bundle_id": "com.example.app" })))
        .await
        .ok();
    api.call("PUT", "/v1/push", t, Some(json!({ "platform": "symbian" }))).await.expect(400, "bad_request");
    api.call("PUT", "/v1/push", t, Some(json!({ "platform": "ios", "apns_token": "not hex" }))).await.expect(400, "bad_request");
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    let tok: String = conn.query_row("SELECT apns_token FROM push_tokens", [], |r| r.get(0)).unwrap();
    assert_eq!(tok, "abcdef0123");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn diagnostics_upload_list_delete() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let alice = register(&api, &code, "alice").await;
    let bob = register(&api, &code, "bob").await;
    let r = api.post("/v1/diagnostics", alice.d(0).t(), json!({ "app": "1.0", "log": ["x"] })).await.ok();
    let id = r.json::<serde_json::Value>()["id"].as_str().unwrap().to_string();
    api.raw("POST", "/v1/diagnostics", alice.d(0).t(), Some(b"not json".to_vec()), "application/json")
        .await
        .expect(400, "bad_request");
    api.raw("POST", "/v1/diagnostics", alice.d(0).t(), Some(vec![b' '; 256 * 1024 + 1]), "application/json")
        .await
        .expect(413, "too_large");
    let list: serde_json::Value = api.get("/v1/diagnostics", alice.d(0).t()).await.ok().json();
    assert_eq!(list["items"].as_array().unwrap().len(), 1);
    assert_eq!(list["items"][0]["id"], id.as_str());
    let other: serde_json::Value = api.get("/v1/diagnostics", bob.d(0).t()).await.ok().json();
    assert!(other["items"].as_array().unwrap().is_empty(), "only the caller's own uploads");
    let file = s.data_dir.join("diagnostics").join(&alice.d(0).device_id).join(format!("{id}.json"));
    assert!(file.is_file());
    api.call("DELETE", "/v1/diagnostics", alice.d(0).t(), None).await.ok();
    let list: serde_json::Value = api.get("/v1/diagnostics", alice.d(0).t()).await.ok().json();
    assert!(list["items"].as_array().unwrap().is_empty());
    assert!(!file.exists());
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn admin_endpoints_need_the_token_and_show_aggregates_only() {
    let s = TestServer::start();
    let api = api(&s);
    api.get("/metrics", None).await.expect(404, "not_found");
    api.get("/admin", None).await.expect(404, "not_found");
    s.stop();

    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.admin_token = Some("adm-secret-token".into());
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    let alice = register(&api, &s.invite(1), "alice").await;
    api.get(&format!("/v1/users/{}", alice.user_id), alice.d(0).t()).await.ok();
    api.get("/metrics", None).await.expect(401, "unauthorized");
    api.get("/metrics", Some("wrong")).await.expect(401, "unauthorized");
    let m = String::from_utf8(api.get("/metrics", Some("adm-secret-token")).await.ok().body).unwrap();
    assert!(m.contains("miisiij_accounts 1"));
    assert!(m.contains("route=\"/v1/users/{user_id}\""));
    assert!(m.contains("miisiij_db_duration_seconds_bucket"));
    assert!(!m.contains(&alice.user_id) && !m.contains("alice") && !m.contains(&alice.d(0).device_id));
    let page = api.get("/admin?token=adm-secret-token", None).await.ok();
    assert!(page.headers["content-type"].to_str().unwrap().starts_with("text/html"));
    let html = String::from_utf8(page.body).unwrap();
    assert!(html.contains("open sockets") && html.contains("/v1/register") && html.contains("diagnostics uploads"));
    assert!(!html.contains(&alice.user_id) && !html.contains("src=") && !html.contains("href="));
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn static_web_client_with_spa_fallback_and_headers() {
    let web = tempfile::tempdir().unwrap();
    std::fs::write(web.path().join("index.html"), "<!doctype html><title>app</title>").unwrap();
    std::fs::write(web.path().join("app.js"), "console.log(1)").unwrap();
    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.web_dir = Some(web.path().to_path_buf());
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    for path in ["/", "/i/abcdef", "/some/deep/route"] {
        let r = api.get(path, None).await.ok();
        assert!(String::from_utf8_lossy(&r.body).contains("<title>app</title>"), "{path}");
        assert_eq!(r.headers["cross-origin-opener-policy"], "same-origin");
        assert_eq!(r.headers["cross-origin-embedder-policy"], "require-corp");
        assert_eq!(r.headers["x-content-type-options"], "nosniff");
        assert_eq!(r.headers["referrer-policy"], "no-referrer");
        assert!(r.headers["content-security-policy"].to_str().unwrap().contains("script-src 'self' 'wasm-unsafe-eval'"));
    }
    assert_eq!(api.get("/app.js", None).await.ok().body, b"console.log(1)");
    api.get("/v1/nothing", None).await.expect(404, "not_found");
    api.get("/v1", None).await.expect(404, "not_found");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn cors_is_off_by_default_and_on_for_listed_origins() {
    let s = TestServer::start();
    let api = api(&s);
    let r = api.http.get(format!("{}/v1/info", s.base_url)).header("origin", "http://localhost:1420").send().await.unwrap();
    assert!(r.headers().get("access-control-allow-origin").is_none());
    s.stop();

    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.cors_origins = vec!["http://localhost:1420".into()];
    let s = TestServer::start_with(cfg);
    let http = reqwest::Client::new();
    let pre = http
        .request(reqwest::Method::OPTIONS, format!("{}/v1/send", s.base_url))
        .header("origin", "http://localhost:1420")
        .header("access-control-request-method", "POST")
        .header("access-control-request-headers", "authorization,content-type")
        .send()
        .await
        .unwrap();
    assert!(pre.status().is_success());
    assert_eq!(pre.headers()["access-control-allow-origin"], "http://localhost:1420");
    let r = http.get(format!("{}/v1/info", s.base_url)).header("origin", "https://evil.example").send().await.unwrap();
    assert!(r.headers().get("access-control-allow-origin").is_none());
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn rate_limits_per_ip_and_per_device() {
    let mut cfg = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    cfg.rate_public = RateLimit { burst: 5, per_sec: 0.01 };
    cfg.rate_device = RateLimit { burst: 4, per_sec: 0.01 };
    let s = TestServer::start_with(cfg);
    let api = Api::new(&s.base_url);
    let alice = register(&api, &s.invite(1), "alice").await; // 1 public request
    for _ in 0..4 {
        api.get("/v1/info", None).await.ok();
    }
    let r = api.get("/v1/info", None).await.expect(429, "rate_limited");
    assert!(r.headers.contains_key("retry-after"));
    api.get("/healthz", None).await.ok();
    for _ in 0..4 {
        api.get("/v1/devices", alice.d(0).t()).await.ok();
    }
    api.get("/v1/devices", alice.d(0).t()).await.expect(429, "rate_limited");
    s.stop();
}
