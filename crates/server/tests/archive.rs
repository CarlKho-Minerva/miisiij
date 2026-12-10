//! The opt-in message archive: one encrypted file per account, stored on
//! disk beside the attachments, readable only by a current device of that
//! account, replaced atomically, never expired, removed with the account.

mod common;

use common::*;
use miisiij_proto::*;
use miisiij_server::{Config, TestServer};
use std::path::{Path, PathBuf};
use std::time::Duration;

fn api(s: &TestServer) -> Api {
    Api::new(&s.base_url)
}

async fn put(api: &Api, dev: &Dev, data: Vec<u8>) -> Resp {
    api.raw("PUT", "/v1/archive", dev.t(), Some(data), "application/octet-stream").await
}

/// Every file under `<data_dir>/archives`, temporary uploads excluded.
fn archive_files(data_dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![data_dir.join("archives")];
    while let Some(d) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else { continue };
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                if p.file_name().is_some_and(|n| n != "tmp") {
                    stack.push(p);
                }
            } else {
                out.push(p);
            }
        }
    }
    out
}

#[tokio::test(flavor = "multi_thread")]
async fn archive_upload_replaces_and_reports() {
    let s = TestServer::start();
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;

    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert_eq!(info.max_archive_bytes, 64 * 1024 * 1024, "the default cap is advertised");

    let none: ArchiveInfo = api.get("/v1/archive/info", alice.d(0).t()).await.ok().json();
    assert_eq!(none, ArchiveInfo::default(), "nothing stored, no recovery record");
    api.get("/v1/archive", alice.d(0).t()).await.expect(404, "not_found");

    let first = rand_bytes(70_000);
    let r1: ArchivePutResp = put(&api, alice.d(0), first.clone()).await.ok().json();
    assert_eq!(r1.size, 70_000);
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body, first);
    let info: ArchiveInfo = api.get("/v1/archive/info", alice.d(0).t()).await.ok().json();
    assert!(info.exists && !info.recovery);
    assert_eq!((info.version.as_deref(), info.size), (Some(r1.version.as_str()), 70_000));

    // A second upload replaces the first: new version, one file on disk.
    let second = rand_bytes(65_600);
    let r2: ArchivePutResp = put(&api, alice.d(0), second.clone()).await.ok().json();
    assert_ne!(r1.version, r2.version);
    let got = api.get("/v1/archive", alice.d(0).t()).await.ok();
    assert_eq!(got.body, second);
    assert_eq!(got.headers.get("content-length").unwrap(), "65600");
    assert_eq!(archive_files(&s.data_dir).len(), 1, "the replaced copy is gone from disk");

    // The archive is not in SQLite, only its metadata.
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    let cols: Vec<String> = conn
        .prepare("SELECT name FROM pragma_table_info('archives')")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(cols, vec!["user_id", "version", "size", "updated_at"]);

    // The recovery record shows up in the info.
    api.raw("PUT", "/v1/backup", alice.d(0).t(), Some(vec![1, 2, 3]), "application/octet-stream").await.ok();
    let info: ArchiveInfo = api.get("/v1/archive/info", alice.d(0).t()).await.ok().json();
    assert!(info.recovery);

    // An empty body is refused.
    put(&api, alice.d(0), Vec::new()).await.expect(400, "bad_request");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn only_a_current_device_of_the_account_reads_it() {
    let s = TestServer::start();
    let api = api(&s);
    let code = s.invite(2);
    let mut alice = register(&api, &code, "alice").await;
    let bob = register(&api, &code, "bob").await;
    let a2 = add_device(&api, &mut alice).await;
    let data = rand_bytes(66_000);
    put(&api, alice.d(0), data.clone()).await.ok();

    // Another device of the same account reads it.
    assert_eq!(api.get("/v1/archive", a2.t()).await.ok().body, data);

    // No token, or a made-up one.
    api.get("/v1/archive", None).await.expect(401, "unauthorized");
    api.get("/v1/archive", Some(&b64::encode(&rand_bytes(32)))).await.expect(401, "unauthorized");
    api.get("/v1/archive/info", None).await.expect(401, "unauthorized");

    // A device of another account gets its own (absent) archive, and there
    // is no path that names someone else's.
    api.get("/v1/archive", bob.d(0).t()).await.expect(404, "not_found");
    api.get(&format!("/v1/archive/{}", alice.user_id), bob.d(0).t()).await.expect(404, "not_found");
    api.get(&format!("/v1/archive/{}", alice.user_id), None).await.expect(404, "not_found");
    let theirs: ArchiveInfo = api.get("/v1/archive/info", bob.d(0).t()).await.ok().json();
    assert!(!theirs.exists);
    // Bob cannot remove it either: his delete touches only his own account.
    api.call("DELETE", "/v1/archive", bob.d(0).t(), None).await.ok();
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body, data);

    // A revoked device is refused with its old credentials.
    api.call("DELETE", &format!("/v1/devices/{}", a2.device_id), alice.d(0).t(), Some(serde_json::to_value(revocation(&alice.aik, &a2.device_id)).unwrap()))
        .await
        .ok();
    api.get("/v1/archive", a2.t()).await.expect(401, "unauthorized");
    put(&api, &a2, rand_bytes(10)).await.expect(401, "unauthorized");
    api.call("DELETE", "/v1/archive", a2.t(), None).await.expect(401, "unauthorized");
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body, data);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn delete_is_idempotent_and_a_versioned_delete_spares_a_newer_copy() {
    let s = TestServer::start();
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;
    let old: ArchivePutResp = put(&api, alice.d(0), rand_bytes(100)).await.ok().json();
    let new: ArchivePutResp = put(&api, alice.d(0), rand_bytes(200)).await.ok().json();

    // A device cleaning up its own older upload does not remove a newer one.
    api.call("DELETE", &format!("/v1/archive?version={}", old.version), alice.d(0).t(), None).await.ok();
    let info: ArchiveInfo = api.get("/v1/archive/info", alice.d(0).t()).await.ok().json();
    assert_eq!(info.version.as_deref(), Some(new.version.as_str()));
    api.call("DELETE", "/v1/archive?version=not-hex", alice.d(0).t(), None).await.expect(400, "bad_request");

    api.call("DELETE", &format!("/v1/archive?version={}", new.version), alice.d(0).t(), None).await.ok();
    api.get("/v1/archive", alice.d(0).t()).await.expect(404, "not_found");
    assert!(archive_files(&s.data_dir).is_empty());

    put(&api, alice.d(0), rand_bytes(300)).await.ok();
    api.call("DELETE", "/v1/archive", alice.d(0).t(), None).await.ok();
    api.call("DELETE", "/v1/archive", alice.d(0).t(), None).await.ok();
    api.get("/v1/archive", alice.d(0).t()).await.expect(404, "not_found");
    assert!(archive_files(&s.data_dir).is_empty());
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_size_cap_holds_and_zero_turns_archives_off() {
    let dir = tempfile::tempdir().unwrap().keep();
    let mut c = Config::for_data_dir(&dir);
    c.archive_max_bytes = 100_000;
    // A full attachment allowance does not stop an archive: it has its own cap.
    c.blob_quota_per_user_bytes = 1;
    let s = TestServer::start_with(c);
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;
    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert_eq!(info.max_archive_bytes, 100_000);
    put(&api, alice.d(0), rand_bytes(100_000)).await.ok();
    put(&api, alice.d(0), rand_bytes(100_001)).await.expect(413, "too_large");
    // The refused upload left the stored copy alone.
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body.len(), 100_000);
    api.raw("POST", "/v1/blobs", alice.d(0).t(), Some(rand_bytes(10)), "application/octet-stream")
        .await
        .expect(507, codes::ACCOUNT_STORAGE_FULL);
    s.stop();

    let mut c = Config::for_data_dir(&dir);
    c.archive_max_bytes = 0;
    let s = TestServer::start_with(c);
    let api = Api::new(&s.base_url);
    let info: ServerInfo = api.get("/v1/info", None).await.ok().json();
    assert_eq!(info.max_archive_bytes, 0);
    put(&api, alice.d(0), rand_bytes(10)).await.expect(403, "forbidden");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn deleting_the_account_removes_the_archive() {
    let s = TestServer::start();
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;
    put(&api, alice.d(0), rand_bytes(1000)).await.ok();
    assert_eq!(archive_files(&s.data_dir).len(), 1);
    api.call("DELETE", "/v1/account", alice.d(0).t(), None).await.ok();
    assert!(archive_files(&s.data_dir).is_empty(), "the file is gone");
    let conn = rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap();
    let n: i64 = conn.query_row("SELECT COUNT(*) FROM archives", [], |r| r.get(0)).unwrap();
    assert_eq!(n, 0, "the row is gone");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn housekeeping_keeps_it_and_a_restart_keeps_it() {
    let dir = tempfile::tempdir().unwrap().keep();
    let mut c = Config::for_data_dir(&dir);
    c.housekeeping_every = Duration::from_millis(50);
    c.admin_token = Some("test-admin-token".into()); // gitleaks:allow (local test token)
    let s = TestServer::start_with(c.clone());
    let api = api(&s);
    let alice = register(&api, &s.invite(1), "alice").await;
    let data = rand_bytes(5000);
    put(&api, alice.d(0), data.clone()).await.ok();

    // Even when it is very old, housekeeping does not expire it.
    let conn = rusqlite::Connection::open(dir.join("miisiij.db")).unwrap();
    conn.execute("UPDATE archives SET updated_at = 1", []).unwrap();
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body, data);

    // The owner's pages count archives and their bytes, nothing else.
    let m = api.get("/metrics", Some("test-admin-token")).await.ok();
    let text = String::from_utf8(m.body).unwrap();
    assert!(text.contains("\nmiisiij_archives 1\n"), "{text}");
    assert!(text.contains("\nmiisiij_archive_bytes 5000\n"), "{text}");
    let page = String::from_utf8(api.get("/admin", Some("test-admin-token")).await.ok().body).unwrap();
    assert!(page.contains("message archives"), "the admin page shows them");
    s.stop();

    let s = TestServer::start_with(c);
    let api = Api::new(&s.base_url);
    assert_eq!(api.get("/v1/archive", alice.d(0).t()).await.ok().body, data);

    // A server restored from a copy that lacks the file (for example an
    // older backup script) says there is no archive, so devices upload
    // again instead of trusting a row with nothing behind it.
    for f in archive_files(&s.data_dir) {
        std::fs::remove_file(f).unwrap();
    }
    let info: ArchiveInfo = api.get("/v1/archive/info", alice.d(0).t()).await.ok().json();
    assert!(!info.exists && info.version.is_none());
    api.get("/v1/archive", alice.d(0).t()).await.expect(404, "not_found");
    s.stop();
}
