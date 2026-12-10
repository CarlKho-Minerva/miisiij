//! Operations drill: back up a live server, lose it, restore it elsewhere,
//! and carry on. Needs `age` and `sqlite3` on PATH (skips with a note if
//! they are missing).

mod common;
use common::*;
use serde_json::json;
use std::process::Command;

fn have(tool: &str) -> bool {
    Command::new("sh").arg("-c").arg(format!("command -v {tool}")).output().map(|o| o.status.success()).unwrap_or(false)
}

#[test]
fn backup_then_restore_onto_a_fresh_server() {
    if !have("age") || !have("age-keygen") || !have("sqlite3") {
        eprintln!("SKIPPED: age and sqlite3 are needed for the restore drill");
        return;
    }
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let mut w = World::new();
    let mut alice = w.user("alice");
    let mut bob = w.user("bob");
    let conv = alice.direct(&bob);
    alice.send(&conv, "before the backup");
    settle(&mut [&mut alice, &mut bob]);
    let photo: Vec<u8> = (0..50_000u32).map(|i| (i % 251) as u8).collect();
    let att: serde_json::Value = serde_json::from_str(&alice.engine.attachment_upload(&photo, &json!({"mime": "image/png", "name": "RESTORE-MARKER.png"}).to_string())).unwrap();
    // Three messages are still waiting on the server for Bob when the backup runs.
    alice.ok("msg.send", json!({"conv_id": conv, "text": "RESTORE-MARKER queued one", "attachments": [att["ok"]]}));
    alice.send(&conv, "queued two");
    alice.send(&conv, "queued three");

    let work = std::env::temp_dir().join(format!("miisiij-drill-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&work);
    std::fs::create_dir_all(&work).unwrap();
    let key = work.join("backup.key");
    let out = Command::new("age-keygen").arg("-o").arg(&key).output().unwrap();
    assert!(out.status.success());
    let recipient = String::from_utf8_lossy(&out.stderr).split_whitespace().last().unwrap().to_string();
    assert!(recipient.starts_with("age1"), "{recipient}");

    // 1. Back up while the server is running.
    let archive = work.join("backup.tar.age");
    let started = std::time::Instant::now();
    let b = Command::new("bash").arg(root.join("deploy/backup.sh")).arg(w.data_dir()).arg(&archive).arg(&recipient).output().unwrap();
    assert!(b.status.success(), "backup failed: {}", String::from_utf8_lossy(&b.stderr));
    let backup_ms = started.elapsed().as_millis();
    let bytes = std::fs::read(&archive).unwrap();
    assert!(bytes.starts_with(b"age-encryption.org/v1"), "the backup must be an age file");
    for marker in ["SQLite format 3", "alice", "miisiij.db", "RESTORE-MARKER"] {
        assert!(!contains(&bytes, marker.as_bytes()), "the backup is readable: {marker}");
    }

    // 2. The server is lost. Restore into an empty directory.
    w.server.take().unwrap().stop();
    let restored = work.join("restored");
    let started = std::time::Instant::now();
    let r = Command::new("bash").arg(root.join("deploy/restore.sh")).arg(&archive).arg(&restored).arg(&key).output().unwrap();
    assert!(r.status.success(), "restore failed: {}", String::from_utf8_lossy(&r.stderr));
    let restore_ms = started.elapsed().as_millis();
    // Restoring on top of existing data is refused.
    let again = Command::new("bash").arg(root.join("deploy/restore.sh")).arg(&archive).arg(&restored).arg(&key).output().unwrap();
    assert!(!again.status.success());
    // The wrong key opens nothing.
    let other = work.join("other.key");
    assert!(Command::new("age-keygen").arg("-o").arg(&other).output().unwrap().status.success());
    let bad = Command::new("bash").arg(root.join("deploy/restore.sh")).arg(&archive).arg(work.join("nope")).arg(&other).output().unwrap();
    assert!(!bad.status.success());

    // 3. A new server on the restored data. Clients reach it at a new address.
    let mut c = miisiij_server::Config::for_data_dir(&restored);
    c.rate_public = miisiij_server::config::RateLimit { burst: 1_000_000, per_sec: 1e6 };
    c.rate_device = c.rate_public;
    let server = miisiij_server::TestServer::start_with(c);
    for cl in [&mut alice, &mut bob] {
        let old = cl.ok("account.get", json!({}))["server"].as_str().unwrap().to_string();
        cl.net.redirect(&old, &server.base_url);
    }
    // Bob gets what was queued, and the attachment opens.
    bob.sync();
    assert_eq!(bob.texts(&conv), vec!["before the backup", "RESTORE-MARKER queued one", "queued two", "queued three"]);
    let got = bob.messages(&conv)[1]["attachments"][0].clone();
    assert_eq!(bob.engine.attachment_download(&got.to_string()).unwrap(), photo);
    // And life goes on, in both directions, with the same identities.
    bob.send(&conv, "after the restore");
    alice.sync();
    assert_eq!(alice.texts(&conv).last().unwrap(), "after the restore");
    alice.send(&conv, "good");
    bob.sync();
    assert_eq!(bob.texts(&conv).last().unwrap(), "good");
    println!("MEASURE backup {} ms ({} bytes), restore {} ms", backup_ms, bytes.len(), restore_ms);
    server.stop();
    let _ = std::fs::remove_dir_all(&work);
}
