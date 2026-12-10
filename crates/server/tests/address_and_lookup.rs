//! Who the server thinks is calling (the address behind our own proxies and
//! the admin endpoint that shows it), and who can find whom by username.

mod common;

use common::*;
use miisiij_proto::*;
use miisiij_server::config::{OpenSignup, RateLimit, UserLookup};
use miisiij_server::{Config, TestServer};
use serde_json::{json, Value};
use std::io::Write;
use std::sync::{Arc, Mutex};

fn cfg(tweak: impl FnOnce(&mut Config)) -> Config {
    let mut c = Config::for_data_dir(tempfile::tempdir().unwrap().keep());
    tweak(&mut c);
    c
}

async fn get_with_xff(api: &Api, path: &str, xff: &[&str]) -> Resp {
    let mut rb = api.http.get(format!("{}{}", api.base, path));
    for v in xff {
        rb = rb.header("x-forwarded-for", *v);
    }
    let r = rb.send().await.unwrap();
    let status = r.status().as_u16();
    let headers = r.headers().clone();
    Resp { status, headers, body: r.bytes().await.unwrap().to_vec() }
}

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

// ---------------------------------------------------------------------------
// Addresses
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn the_admin_address_report_needs_the_token_and_is_never_logged() {
    let cap = Capture::default();
    let writer = cap.clone();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new("debug"))
        .with_ansi(false)
        .with_writer(move || writer.clone())
        .init();

    // No admin token configured: the endpoint does not exist.
    let s = TestServer::start();
    let api = Api::new(&s.base_url);
    api.get("/admin/client-address", None).await.expect(404, "not_found");
    s.stop();

    let s = TestServer::start_with(cfg(|c| {
        c.admin_token = Some("adm-token".into());
        c.trust_proxy = true;
    }));
    let api = Api::new(&s.base_url);
    api.get("/admin/client-address", None).await.expect(401, "unauthorized");
    get_with_xff(&api, "/admin/client-address?token=wrong", &["203.0.113.99"]).await.expect(401, "unauthorized");
    let r = get_with_xff(&api, "/admin/client-address?token=adm-token", &["198.51.100.66, 203.0.113.99, 10.0.2.2"]).await.ok();
    assert_eq!(r.headers["cache-control"], "no-store");
    let v: Value = r.json();
    assert_eq!(v["client_address"], "203.0.113.99");
    assert_eq!(v["rate_limit_key"], "203.0.113.99");
    assert_eq!(v["trust_proxy"], true);
    assert_eq!(v["x_forwarded_for"], json!(["198.51.100.66, 203.0.113.99, 10.0.2.2"]));
    assert!(v["tcp_peer"].as_str().unwrap().starts_with("127.0.0.1:"));
    // Only our own proxies: unknown, and the rate limit falls back to the peer.
    let r = api.get("/admin/client-address?token=adm-token", None).await.ok();
    let v: Value = r.json();
    assert_eq!(v["client_address"], Value::Null);
    assert_eq!(v["rate_limit_key"], "127.0.0.1");
    s.stop();

    let logs = String::from_utf8(cap.0.lock().unwrap().clone()).unwrap();
    assert!(logs.contains("/admin/client-address"), "the request itself is logged by route");
    for needle in ["203.0.113.99", "198.51.100.66", "adm-token"] {
        assert!(!logs.contains(needle), "{needle} reached the log");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn the_public_rate_limit_is_per_visitor_and_forged_headers_do_not_escape_it() {
    let s = TestServer::start_with(cfg(|c| {
        c.trust_proxy = true;
        c.rate_public = RateLimit { burst: 3, per_sec: 0.01 };
    }));
    let api = Api::new(&s.base_url);
    // Visitor A, as the router and Caddy would forward it. Each request
    // forges a different left-most address; it is still A.
    for forged in ["1.1.1.1", "2.2.2.2", "10.1.1.1"] {
        get_with_xff(&api, "/v1/info", &[&format!("{forged}, 203.0.113.5, 10.0.2.2")]).await.ok();
    }
    get_with_xff(&api, "/v1/info", &["9.9.9.9, 203.0.113.5, 10.0.2.2"]).await.expect(429, "rate_limited");
    // Visitor B has a bucket of its own.
    get_with_xff(&api, "/v1/info", &["198.51.100.7, 10.0.2.2"]).await.ok();
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn extra_proxy_ranges_are_skipped_for_open_sign_up() {
    // A router in shared address space (100.64.0.0/10) is only treated as
    // ours when configured; until then it is the "visitor".
    let s = TestServer::start_with(cfg(|c| {
        c.trust_proxy = true;
        c.admin_token = Some("adm".into());
        c.trusted_proxies = miisiij_server::client_addr::parse_ranges("100.64.0.0/10").unwrap();
    }));
    let api = Api::new(&s.base_url);
    let v: Value = get_with_xff(&api, "/admin/client-address?token=adm", &["203.0.113.5, 100.64.9.9"]).await.ok().json();
    assert_eq!(v["client_address"], "203.0.113.5");
    assert!(v["our_proxy_ranges"].as_array().unwrap().iter().any(|r| r == "100.64.0.0/10"));
    s.stop();
}

// ---------------------------------------------------------------------------
// Username lookup
// ---------------------------------------------------------------------------

#[tokio::test(flavor = "multi_thread")]
async fn shared_lookup_finds_only_people_you_already_talk_to() {
    let s = TestServer::start_with(cfg(|c| c.user_lookup = UserLookup::Shared));
    let api = Api::new(&s.base_url);
    let code = s.invite(3);
    let grandma = register(&api, &code, "lola_rosa").await;
    let family = register(&api, &code, "apo_ben").await;
    let stranger = register(&api, &code, "stranger").await;
    let g = group_with(&api, grandma.d(0), &[family.d(0)]).await;

    // Family finds her; she finds herself.
    let found: UserInfo = api.get("/v1/users/lookup?username=lola_rosa", family.d(0).t()).await.ok().json();
    assert_eq!(found.user_id, grandma.user_id);
    api.get("/v1/users/lookup?username=lola_rosa", grandma.d(0).t()).await.ok();

    // A stranger's lookup of her existing name is indistinguishable from a
    // name that does not exist: same status, same headers that matter,
    // same body, byte for byte.
    let taken = api.get("/v1/users/lookup?username=lola_rosa", stranger.d(0).t()).await;
    let missing = api.get("/v1/users/lookup?username=no_such_one", stranger.d(0).t()).await;
    assert_eq!(taken.status, 404);
    assert_eq!((taken.status, &taken.body), (missing.status, &missing.body));
    assert_eq!(taken.headers.get("content-type"), missing.headers.get("content-type"));
    assert_eq!(taken.headers.get("content-length"), missing.headers.get("content-length"));

    // Everything by user id is unchanged: an invitation link carries the id.
    api.get(&format!("/v1/users/{}", grandma.user_id), stranger.d(0).t()).await.ok();

    // Once they share a conversation the stranger can find her; after being
    // removed from it, no longer.
    let mut add = commit_body(&g, 1, &[stranger.d(0)], &[]);
    send(&api, grandma.d(0), &add).await.ok();
    api.get("/v1/users/lookup?username=lola_rosa", stranger.d(0).t()).await.ok();
    add = commit_body(&g, 2, &[], &[stranger.d(0)]);
    send(&api, grandma.d(0), &add).await.ok();
    api.get("/v1/users/lookup?username=lola_rosa", stranger.d(0).t()).await.expect(404, "not_found");
    s.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn anyone_lookup_is_the_first_behaviour_and_the_default_follows_open_sign_up() {
    let s = TestServer::start_with(cfg(|c| c.user_lookup = UserLookup::Anyone));
    let api = Api::new(&s.base_url);
    let code = s.invite(2);
    let a = register(&api, &code, "alice").await;
    let b = register(&api, &code, "bob").await;
    let found: UserInfo = api.get("/v1/users/lookup?username=alice", b.d(0).t()).await.ok().json();
    assert_eq!(found.user_id, a.user_id);
    api.get("/v1/users/lookup?username=nobody", b.d(0).t()).await.expect(404, "not_found");
    s.stop();

    // Read from the environment the way the server does: open sign-up on and
    // no lookup setting means `shared`.
    let dir = tempfile::tempdir().unwrap().keep();
    let env = [("MIISIIJ_DATA_DIR", dir.to_str().unwrap().to_string()), ("MIISIIJ_OPEN_SIGNUP", "1".to_string())];
    let c = Config::from_lookup(|k| env.iter().find(|(n, _)| *n == k).map(|(_, v)| v.clone())).unwrap();
    assert_eq!(c.user_lookup, UserLookup::Shared);
    assert_eq!(c.open_signup, OpenSignup { enabled: true, max_accounts: 300, per_ip_per_day: 5 });
    let s = TestServer::start_with(c);
    let api = Api::new(&s.base_url);
    let code = s.invite(2);
    register(&api, &code, "alice").await;
    let b = register(&api, &code, "bob").await;
    api.get("/v1/users/lookup?username=alice", b.d(0).t()).await.expect(404, "not_found");
    s.stop();
}
