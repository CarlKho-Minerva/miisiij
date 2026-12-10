//! Accounts without an invitation ("open sign-up"), its caps, the
//! per-address daily limit and its privacy, the per-account attachment
//! allowance, and the upgrade of a database made by the first schema.

mod common;

use common::*;
use miisiij_proto::*;
use miisiij_server::config::OpenSignup;
use miisiij_server::{Config, TestServer};
use serde_json::json;

fn cfg(tweak: impl FnOnce(&mut Config)) -> Config {
    let mut c = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    tweak(&mut c);
    c
}

fn open(max_accounts: u64, per_ip_per_day: u32) -> OpenSignup {
    OpenSignup { enabled: true, max_accounts, per_ip_per_day }
}

/// Registers with no invitation, optionally as if forwarded for `xff`.
async fn open_register(api: &Api, xff: Option<&str>, username: &str) -> Resp {
    let req = RegisterReq {
        invite: String::new(),
        username: username.to_string(),
        display_name: username.to_string(),
        cert: cert(&new_key(), &device_id(), now()),
        key_packages: vec![kp(1, false), kp(2, true)],
    };
    let mut rb = api.http.post(format!("{}/v1/register", api.base)).json(&req);
    if let Some(x) = xff {
        rb = rb.header("x-forwarded-for", x);
    }
    let r = rb.send().await.expect("request failed");
    let status = r.status().as_u16();
    let headers = r.headers().clone();
    Resp { status, headers, body: r.bytes().await.unwrap().to_vec() }
}

fn account_of(r: Resp, username: &str) -> Account {
    let resp: RegisterResp = r.ok().json();
    Account {
        aik: new_key(),
        user_id: resp.user_id.clone(),
        username: username.to_string(),
        devices: vec![Dev { user_id: resp.user_id, device_id: resp.device_id, token: resp.token }],
    }
}

async fn info(api: &Api) -> ServerInfo {
    api.get("/v1/info", None).await.ok().json()
}

fn db(s: &TestServer) -> rusqlite::Connection {
    rusqlite::Connection::open(s.data_dir.join("miisiij.db")).unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn no_invitation_is_refused_while_the_door_is_off() {
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    assert!(!info(&api).await.open_signup);
    let r = open_register(&api, None, "stranger").await.expect(403, "signup_closed");
    assert!(r.json::<ApiError>().message.contains("not taking new families"));
    // Invitations work exactly as before.
    register(&api, &s.invite(1), "invited").await;
    // A malformed code is still an invalid invitation, not an open sign-up.
    try_register(&api, " ", "spacey", &new_key(), &device_id()).await.expect(410, "invite_invalid");
    let n: i64 = db(&s).query_row("SELECT COUNT(*) FROM signup_counts", [], |r| r.get(0)).unwrap();
    assert_eq!(n, 0);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn with_the_door_open_a_stranger_gets_an_ordinary_account() {
    let s = TestServer::start_with(cfg(|c| c.open_signup = open(300, 5)));
    let api = Api::new(&s.base_url);
    let raw: serde_json::Value = api.get("/v1/info", None).await.ok().json();
    assert_eq!(raw["open_signup"], true);
    let first = account_of(open_register(&api, None, "founder").await, "founder");
    let t = first.d(0).t();
    // Afterwards it behaves like any account: no inviter, can invite,
    // start a group alone and store an attachment.
    let me: UserInfo = api.get("/v1/devices", t).await.ok().json();
    assert_eq!(me.username, "founder");
    let inv: CreateInviteResp = api.post("/v1/invites", t, json!({ "max_uses": 3 })).await.ok().json();
    let ii: InviteInfo = api.get(&format!("/v1/invites/{}", inv.code), None).await.ok().json();
    assert_eq!(ii.inviter.unwrap().username, "founder");
    create_group(&api, first.d(0)).await;
    api.raw("POST", "/v1/blobs", t, Some(vec![1; 100]), "application/octet-stream").await.ok();
    // The family code from the founder brings someone in.
    register(&api, &inv.code, "mama").await;
    // Validation still applies before anything is counted.
    open_register(&api, None, "Bad Name").await.expect(400, "bad_request");
    open_register(&api, None, "founder").await.expect(409, "username_taken");
    let count: i64 = db(&s).query_row("SELECT SUM(count) FROM signup_counts", [], |r| r.get(0)).unwrap();
    assert_eq!(count, 1, "only the successful open sign-up is counted");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_cap_shuts_the_door_but_not_invitations() {
    let s = TestServer::start_with(cfg(|c| c.open_signup = open(2, 10)));
    let api = Api::new(&s.base_url);
    register(&api, &s.invite(1), "invited_one").await;
    assert!(info(&api).await.open_signup);
    open_register(&api, None, "open_one").await.ok();
    // Two accounts: the cap is reached, and the info flag says so.
    assert!(!info(&api).await.open_signup);
    let r = open_register(&api, None, "open_two").await.expect(403, "signup_full");
    assert!(r.json::<ApiError>().message.contains("full"));
    register(&api, &s.invite(1), "invited_two").await;
    assert!(!info(&api).await.open_signup);
    let n: i64 = db(&s).query_row("SELECT COUNT(*) FROM users", [], |r| r.get(0)).unwrap();
    assert_eq!(n, 3);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn each_address_gets_its_daily_allowance_and_an_unknown_address_is_refused() {
    let s = TestServer::start_with(cfg(|c| {
        c.open_signup = open(300, 2);
        c.trust_proxy = true;
    }));
    let api = Api::new(&s.base_url);
    let home = "198.51.100.20, 203.0.113.5";
    open_register(&api, Some(home), "home_one").await.ok();
    open_register(&api, Some(home), "home_two").await.ok();
    let r = open_register(&api, Some(home), "home_three").await.expect(429, "signup_limited");
    let wait: u64 = r.headers["retry-after"].to_str().unwrap().parse().unwrap();
    assert!((1..=86400).contains(&wait));
    assert!(r.json::<ApiError>().message.contains("tomorrow"));
    // Another address still gets in.
    open_register(&api, Some("198.51.100.9"), "elsewhere").await.ok();
    // IPv6: the whole /64 shares one allowance.
    open_register(&api, Some("2001:db8:5:6::1"), "six_one").await.ok();
    open_register(&api, Some("2001:db8:5:6::2"), "six_two").await.ok();
    open_register(&api, Some("2001:db8:5:6:ffff::3"), "six_three").await.expect(429, "signup_limited");
    open_register(&api, Some("2001:db8:5:7::1"), "six_other").await.ok();
    // Behind a trusted proxy, no forwarded address means no way to count:
    // refuse rather than skip the limit.
    let r = open_register(&api, None, "nowhere").await.expect(403, "signup_closed");
    assert!(r.json::<ApiError>().message.contains("could not check"));
    open_register(&api, Some("not an address"), "garbled").await.expect(403, "signup_closed");
    // Invitations ignore the per-address limit.
    let code = s.invite(1);
    let req = RegisterReq {
        invite: code,
        username: "invited_home".into(),
        display_name: String::new(),
        cert: cert(&new_key(), &device_id(), now()),
        key_packages: vec![],
    };
    let r = api.http.post(format!("{}/v1/register", api.base)).header("x-forwarded-for", home).json(&req).send().await.unwrap();
    assert_eq!(r.status().as_u16(), 200);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn the_database_never_holds_a_raw_address() {
    let s = TestServer::start_with(cfg(|c| {
        c.open_signup = open(300, 5);
        c.trust_proxy = true;
    }));
    let api = Api::new(&s.base_url);
    open_register(&api, Some("203.0.113.77"), "privacy_a").await.ok();
    open_register(&api, Some("2001:db8:abcd:12::7"), "privacy_b").await.ok();
    let conn = db(&s);
    let rows: Vec<(i64, Vec<u8>, i64)> = conn
        .prepare("SELECT day, addr_hash, count FROM signup_counts")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(rows.len(), 2);
    let today = (now() / 86400) as i64;
    let v4 = [203u8, 0, 113, 77];
    let v6_prefix = [0x20u8, 0x01, 0x0d, 0xb8, 0xab, 0xcd, 0x00, 0x12];
    for (day, hash, count) in &rows {
        assert_eq!((*day, hash.len(), *count), (today, 16, 1));
        assert!(!hash.windows(4).any(|w| w == v4) && !hash.windows(8).any(|w| w == v6_prefix));
    }
    drop(conn);
    // No table and no file in the data directory spells the address out.
    let dir = s.data_dir.clone();
    s.stop();
    let all = all_files(&dir);
    for needle in ["203.0.113.77", "2001:db8:abcd:12"] {
        assert!(!contains(&all, needle.as_bytes()), "{needle} found on disk");
    }
}

fn all_files(dir: &std::path::Path) -> Vec<u8> {
    let mut out = Vec::new();
    for e in std::fs::read_dir(dir).unwrap().flatten() {
        let p = e.path();
        if p.is_dir() {
            out.extend(all_files(&p));
        } else {
            out.extend(std::fs::read(&p).unwrap_or_default());
        }
    }
    out
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

#[tokio::test(flavor = "multi_thread")]
async fn concurrent_sign_ups_for_the_last_place_admit_exactly_one() {
    let s = TestServer::start_with(cfg(|c| {
        c.open_signup = open(3, 1000);
        c.rate_public = miisiij_server::config::RateLimit { burst: 10_000, per_sec: 10_000.0 };
    }));
    let api = Api::new(&s.base_url);
    register(&api, &s.invite(2), "early_one").await;
    open_register(&api, None, "early_two").await.ok();
    let mut tasks = Vec::new();
    for i in 0..16 {
        let api = api.clone();
        tasks.push(tokio::spawn(async move { open_register(&api, None, &format!("racer_{i}")).await }));
    }
    let (mut won, mut full) = (0, 0);
    for t in tasks {
        let r = t.await.unwrap();
        match r.status {
            200 => won += 1,
            403 => {
                assert_eq!(r.code(), "signup_full");
                full += 1;
            }
            other => panic!("unexpected {other}: {}", String::from_utf8_lossy(&r.body)),
        }
    }
    assert_eq!((won, full), (1, 15));
    let n: i64 = db(&s).query_row("SELECT COUNT(*) FROM users", [], |r| r.get(0)).unwrap();
    assert_eq!(n, 3);
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn each_account_has_its_own_attachment_allowance() {
    let s = TestServer::start_with(cfg(|c| {
        c.blob_quota_bytes = 10_000;
        c.blob_quota_per_user_bytes = 1000;
    }));
    let api = Api::new(&s.base_url);
    let code = s.invite(3);
    let alice = register(&api, &code, "alice").await;
    let bob = register(&api, &code, "bob").await;
    let up = |a: &Account, n: usize| {
        let api = api.clone();
        let t = a.d(0).token.clone();
        async move { api.raw("POST", "/v1/blobs", Some(&t), Some(vec![7u8; n]), "application/octet-stream").await }
    };
    let first: BlobResp = up(&alice, 600).await.ok().json();
    let r = up(&alice, 600).await.expect(507, "account_storage_full");
    assert!(r.json::<ApiError>().message.contains("30 days"));
    up(&alice, 400).await.ok();
    up(&alice, 1).await.expect(507, "account_storage_full");
    // Bob's allowance is his own.
    up(&bob, 900).await.ok();
    // No temp file is left behind by a refused upload.
    assert!(std::fs::read_dir(s.data_dir.join("blobs/tmp")).unwrap().next().is_none());

    // Expiry releases the allowance.
    let mut conn = miisiij_server::db::open(&s.data_dir).unwrap();
    conn.execute("UPDATE blobs SET created_at = 1 WHERE blob_id = ?1", [&first.blob_id]).unwrap();
    let (rep, _) = miisiij_server::housekeeping::expire_rows(&mut conn, now(), now() * 1000, &s.data_dir).unwrap();
    assert_eq!(rep.blobs, 1);
    up(&alice, 600).await.ok();
    up(&alice, 1).await.expect(507, "account_storage_full");

    // Deleting the account releases it too: its blobs stay readable for the
    // people they were sent to until they expire, but count for nobody.
    let kept: BlobResp = up(&bob, 100).await.ok().json();
    api.call("DELETE", "/v1/account", bob.d(0).t(), None).await.ok();
    let owned: i64 = conn.query_row("SELECT COUNT(*) FROM blobs WHERE uploader = ?1", [&bob.user_id], |r| r.get(0)).unwrap();
    assert_eq!(owned, 0);
    let orphaned: i64 = conn.query_row("SELECT COUNT(*) FROM blobs WHERE uploader IS NULL", [], |r| r.get(0)).unwrap();
    assert_eq!(orphaned, 2);
    api.get(&format!("/v1/blobs/{}", kept.blob_id), alice.d(0).t()).await.ok();

    // 0 means no per-account limit.
    drop(conn);
    s.stop();
    let s = TestServer::start_with(cfg(|c| {
        c.blob_quota_bytes = 10_000;
        c.blob_quota_per_user_bytes = 0;
    }));
    let api = Api::new(&s.base_url);
    let carol = register(&api, &s.invite(1), "carol").await;
    for _ in 0..3 {
        api.raw("POST", "/v1/blobs", carol.d(0).t(), Some(vec![1; 3000]), "application/octet-stream").await.ok();
    }
    api.raw("POST", "/v1/blobs", carol.d(0).t(), Some(vec![1; 3000]), "application/octet-stream")
        .await
        .expect(507, "storage_full");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn a_database_from_the_first_schema_upgrades_in_place() {
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().unwrap().keep();
    // Build the database exactly as the previous release did: schema step 1
    // only, with rows written in its column layout.
    {
        let conn = miisiij_server::db::open_at_version(&dir, 1).unwrap();
        assert_eq!(miisiij_server::db::schema_version(&conn).unwrap(), 1);
        let token = "old-device-token";
        let hash = Sha256::digest(token.as_bytes()).to_vec();
        conn.execute("INSERT INTO users VALUES ('uold', 'oldtimer', 'Old', x'00', 1)", []).unwrap();
        conn.execute("INSERT INTO devices VALUES ('dold', 'uold', '{}', ?1, 1, 1)", [hash]).unwrap();
        conn.execute(&format!("INSERT INTO blobs VALUES ('{}', 900, {})", "ab".repeat(16), now()), []).unwrap();
    }
    let s = TestServer::start_with(cfg(|c| {
        c.data_dir = dir.clone();
        c.blob_quota_per_user_bytes = 1000;
        c.open_signup = open(300, 5);
    }));
    let api = Api::new(&s.base_url);
    {
        let conn = db(&s);
        // Step 2 (open sign-up) and step 3 (message archives) both ran.
        assert_eq!(miisiij_server::db::schema_version(&conn).unwrap(), 3);
        let archives: i64 = conn.query_row("SELECT COUNT(*) FROM archives", [], |r| r.get(0)).unwrap();
        assert_eq!(archives, 0);
        let uploader: Option<String> =
            conn.query_row("SELECT uploader FROM blobs", [], |r| r.get(0)).unwrap();
        assert!(uploader.is_none(), "old blobs count for nobody");
    }
    // The old account still works, and its 900 old bytes count for nobody.
    let me: UserInfo = api.get("/v1/devices", Some("old-device-token")).await.ok().json();
    assert_eq!(me.username, "oldtimer");
    api.raw("POST", "/v1/blobs", Some("old-device-token"), Some(vec![1; 1000]), "application/octet-stream").await.ok();
    // And the new door works on the upgraded database.
    open_register(&api, None, "newcomer").await.ok();
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn admin_and_metrics_show_the_door() {
    let s = TestServer::start_with(cfg(|c| {
        c.admin_token = Some("adm".into());
        c.open_signup = open(2, 5);
    }));
    let api = Api::new(&s.base_url);
    open_register(&api, None, "one").await.ok();
    let m = String::from_utf8(api.get("/metrics", Some("adm")).await.ok().body).unwrap();
    for line in [
        "miisiij_open_signup_enabled 1",
        "miisiij_open_signup_available 1",
        "miisiij_open_signup_max_accounts 2",
        "miisiij_open_signups_today 1",
    ] {
        assert!(m.contains(line), "{line} missing");
    }
    open_register(&api, None, "two").await.ok();
    let m = String::from_utf8(api.get("/metrics", Some("adm")).await.ok().body).unwrap();
    assert!(m.contains("miisiij_open_signup_available 0") && m.contains("miisiij_open_signups_today 2"));
    let html = String::from_utf8(api.get("/admin?token=adm", None).await.ok().body).unwrap();
    assert!(html.contains("on, full") && html.contains("2 / 2") && html.contains("open sign-ups today"));
    s.stop();

    let s = TestServer::start_with(cfg(|c| c.admin_token = Some("adm".into())));
    let api = Api::new(&s.base_url);
    let m = String::from_utf8(api.get("/metrics", Some("adm")).await.ok().body).unwrap();
    assert!(m.contains("miisiij_open_signup_enabled 0") && m.contains("miisiij_open_signup_available 0"));
    s.stop();
}
