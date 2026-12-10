//! Privacy regression: exercise every route that carries opaque bytes with
//! encrypted-looking random payloads that hide a recognisable marker, then
//! check that nothing the process logged (at debug level, stricter than the
//! default) contains the payloads, the marker in any encoding, tokens,
//! usernames or user ids.

mod common;

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use common::*;
use miisiij_proto::*;
use miisiij_server::TestServer;
use serde_json::json;
use std::io::Write;
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Clone, Default)]
struct Capture(Arc<Mutex<Vec<u8>>>);

impl Write for Capture {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(buf);
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

const MARKER: &[u8] = b"MIISIIJ-PLAINTEXT-CANARY-5d1c";

/// Random bytes with the marker hidden in the middle.
fn payload() -> Vec<u8> {
    let mut p = rand_bytes(96);
    p.extend_from_slice(MARKER);
    p.extend(rand_bytes(96));
    p
}

/// Every form a payload could take in a log line.
fn needles(p: &[u8]) -> Vec<String> {
    let mut n = vec![
        URL_SAFE_NO_PAD.encode(p),
        base64::engine::general_purpose::STANDARD.encode(p),
        hex::encode(p),
        format!("{p:?}"),
        String::from_utf8_lossy(&p[..40]).into_owned(),
    ];
    // Base64 of the marker at each alignment.
    for off in 0..3 {
        let enc = URL_SAFE_NO_PAD.encode(&p[96 - off..96 + MARKER.len()]);
        n.push(enc[4..enc.len() - 4].to_string());
    }
    n
}

#[tokio::test(flavor = "multi_thread")]
async fn logs_never_contain_payloads_tokens_or_usernames() {
    let cap = Capture::default();
    let writer = cap.clone();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("debug"))
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .init();

    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    let code = s.invite(2);
    let mut alice = register(&api, &code, "canary_alice").await;
    let bob = register(&api, &code, "canary_bobby").await;
    let a2 = add_device(&api, &mut alice).await;
    let (a, b) = (alice.d(0).clone(), bob.d(0).clone());
    let mut payloads = Vec::new();

    // Group, commit with a Welcome carrying the marker, app messages.
    let g = create_group(&api, &a).await;
    let welcome = payload();
    let commit_payload = payload();
    let mut c = send_body(&g, 0, "commit", &commit_payload);
    c["commit"] = json!({ "add": [{ "device_id": b.device_id, "welcome": b64::encode(&welcome) }] });
    send(&api, &a, &c).await.ok();
    payloads.extend([welcome, commit_payload]);
    let mut ws = ws_connect(&s.ws_url(), &b.token).await;
    for _ in 0..3 {
        let p = payload();
        send(&api, &a, &send_body(&g, 1, "app", &p)).await.ok();
        assert!(next_env(&mut ws, Duration::from_secs(5)).await.is_some());
        payloads.push(p);
    }
    let p = payload();
    let mut eph = send_body(&g, 1, "app", &p);
    eph["ephemeral"] = json!(true);
    send(&api, &a, &eph).await.ok();
    assert!(next_env(&mut ws, Duration::from_secs(5)).await.is_some());
    payloads.push(p);
    // A rejected send with a marker payload must not echo it either.
    let p = payload();
    send(&api, &a, &send_body(&g, 0, "app", &p)).await.expect(409, "epoch_conflict");
    payloads.push(p);
    let items = mailbox_all(&api, &b).await;
    ack(&api, &b, items.last().unwrap().seq).await;

    // Blob, backup, link, key packages, diagnostics.
    let p = payload();
    let blob: BlobResp = api.raw("POST", "/v1/blobs", a.t(), Some(p.clone()), "application/octet-stream").await.ok().json();
    assert_eq!(api.get(&format!("/v1/blobs/{}", blob.blob_id), b.t()).await.ok().body, p);
    payloads.push(p);
    let p = payload();
    api.raw("PUT", "/v1/backup", a.t(), Some(p.clone()), "application/octet-stream").await.ok();
    api.get(&format!("/v1/backup/{}", alice.user_id), None).await.ok();
    payloads.push(p);
    let p = payload();
    let link = hex_id();
    api.call("PUT", &format!("/v1/link/{link}"), a.t(), Some(serde_json::to_value(LinkBlob { sealed: p.clone() }).unwrap())).await.ok();
    api.get(&format!("/v1/link/{link}"), None).await.ok();
    payloads.push(p);
    let p = payload();
    api.post("/v1/keypackages", a.t(), json!({ "key_packages": [{ "kp": b64::encode(&p) }] })).await.ok();
    api.post("/v1/keypackages/claim", b.t(), json!({ "device_ids": [a.device_id] })).await.ok();
    payloads.push(p);
    let diag = format!("{{\"note\":\"{}\"}}", String::from_utf8_lossy(MARKER));
    api.raw("POST", "/v1/diagnostics", a.t(), Some(diag.into_bytes()), "application/json").await.ok();

    // Usernames and user ids in paths.
    api.get("/v1/users/lookup?username=canary_bobby", a.t()).await.ok();
    api.get(&format!("/v1/users/{}", bob.user_id), a.t()).await.ok();
    api.get("/v1/invites/somecanarycode", None).await.ok();
    // Revocation (signed body) and account deletion.
    let rev = revocation(&alice.aik, &a2.device_id);
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), a.t(), Some(serde_json::to_value(&rev).unwrap())).await.ok();
    drop(ws);
    s.stop();

    let logs = String::from_utf8(cap.0.lock().unwrap().clone()).unwrap();
    assert!(logs.contains("route=/v1/send"), "the capture works and logs route templates:\n{logs}");
    assert!(logs.contains("route=/v1/users/{user_id}"));
    let marker = String::from_utf8_lossy(MARKER).into_owned();
    let mut forbidden: Vec<(String, String)> = vec![
        ("marker".into(), marker.clone()),
        ("marker hex".into(), hex::encode(MARKER)),
        ("username".into(), "canary_alice".into()),
        ("username".into(), "canary_bobby".into()),
        ("invite path".into(), "somecanarycode".into()),
        ("user id".into(), alice.user_id.clone()),
        ("user id".into(), bob.user_id.clone()),
        ("invite".into(), code.clone()),
        ("link id".into(), link.clone()),
        ("group id".into(), g.clone()),
        ("blob id".into(), blob.blob_id.clone()),
        ("revocation signature".into(), b64::encode(&rev.aik_sig)),
    ];
    for d in [&a, &b, &a2] {
        forbidden.push(("token".into(), d.token.clone()));
        forbidden.push(("device id".into(), d.device_id.clone()));
    }
    for p in &payloads {
        for n in needles(p) {
            forbidden.push(("payload".into(), n));
        }
    }
    for (what, needle) in &forbidden {
        assert!(!logs.contains(needle.as_str()), "logs contain a {what}: {needle}\n--- logs ---\n{logs}");
    }
}
