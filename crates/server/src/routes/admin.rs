//! `GET /metrics` (Prometheus text) and `GET /admin` (one HTML page).
//! Aggregates only. Both need the admin token; without one configured they
//! do not exist (404).

use super::{bearer, ApiErr, AppState};
use crate::metrics::Gauges;
use axum::extract::{ConnectInfo, Query, Request, State};
use axum::http::{header, HeaderMap};
use axum::response::{IntoResponse, Response};
use rusqlite::Connection;
use serde::Deserialize;
use std::fmt::Write as _;
use subtle::ConstantTimeEq;

/// Aggregate counts, shared with `miisiij-server stats`.
pub fn gauges(c: &Connection, now_secs: u64) -> rusqlite::Result<Gauges> {
    let n = |sql: &str| -> rusqlite::Result<u64> { c.query_row(sql, [], |r| r.get::<_, i64>(0)).map(|v| v.max(0) as u64) };
    Ok(Gauges {
        accounts: n("SELECT COUNT(*) FROM users")?,
        devices: n("SELECT COUNT(*) FROM devices")?,
        groups: n("SELECT COUNT(*) FROM groups")?,
        mailbox_items: n("SELECT COUNT(*) FROM mailbox")?,
        blobs: n("SELECT COUNT(*) FROM blobs")?,
        blob_bytes: n("SELECT COALESCE(SUM(size), 0) FROM blobs")?,
        archives: n("SELECT COUNT(*) FROM archives")?,
        archive_bytes: n("SELECT COALESCE(SUM(size), 0) FROM archives")?,
        diagnostics: n("SELECT COUNT(*) FROM diagnostics")?,
        key_packages: n("SELECT COUNT(*) FROM key_packages")?,
        open_invites: c.query_row(
            "SELECT COUNT(*) FROM invites WHERE uses < max_uses AND expires_at > ?1",
            [now_secs],
            |r| r.get::<_, i64>(0),
        )? as u64,
        open_signups_today: c.query_row(
            "SELECT COALESCE(SUM(count), 0) FROM signup_counts WHERE day = ?1",
            [crate::signup::day_of(now_secs)],
            |r| r.get::<_, i64>(0),
        )?
        .max(0) as u64,
        open_signup_enabled: false,
        open_signup_max_accounts: 0,
    })
}

#[derive(Deserialize)]
pub struct TokenQuery {
    token: Option<String>,
}

fn admin_ok(state: &AppState, headers: &HeaderMap, q: &TokenQuery) -> Result<(), ApiErr> {
    let Some(expected) = state.config.admin_token.as_deref() else { return Err(ApiErr::not_found()) };
    let given = bearer(headers).or_else(|| q.token.clone()).unwrap_or_default();
    if bool::from(given.as_bytes().ct_eq(expected.as_bytes())) {
        Ok(())
    } else {
        Err(ApiErr::unauthorized())
    }
}

async fn load_gauges(state: &AppState) -> Result<Gauges, ApiErr> {
    let now = super::now_secs();
    let mut g = state.db.call(move |c| gauges(c, now)).await?;
    g.open_signup_enabled = state.config.open_signup.enabled;
    g.open_signup_max_accounts = state.config.open_signup.max_accounts;
    Ok(g)
}

pub async fn metrics(State(state): State<AppState>, headers: HeaderMap, Query(q): Query<TokenQuery>) -> Result<Response, ApiErr> {
    admin_ok(&state, &headers, &q)?;
    let g = load_gauges(&state).await?;
    let text = state.metrics.prometheus(&g, state.hub.open_sockets(), state.config.livekit.is_some(), state.push.is_some());
    Ok(([(header::CONTENT_TYPE, "text/plain; version=0.0.4")], text).into_response())
}

/// `GET /admin/client-address`: what this server derived as the caller's
/// address and the raw forwarding headers it received, so the owner can
/// check the proxy chain from outside after a deployment. Admin token only;
/// nothing here is logged (the request log has the route template and the
/// status, never addresses or headers).
pub async fn client_address(State(state): State<AppState>, Query(q): Query<TokenQuery>, request: Request) -> Result<Response, ApiErr> {
    let headers = request.headers();
    admin_ok(&state, headers, &q)?;
    let peer = request.extensions().get::<ConnectInfo<std::net::SocketAddr>>().map(|c| c.0);
    let all = |name: &str| -> Vec<String> {
        headers.get_all(name).iter().map(|v| v.to_str().unwrap_or("(not text)").to_string()).collect()
    };
    let derived = super::strict_client_ip(&state, headers, peer);
    let rate_key = super::client_ip(&state, headers, peer);
    let mut ranges: Vec<String> = crate::client_addr::BUILT_IN_PROXY_RANGES.iter().map(|r| r.to_string()).collect();
    ranges.extend(state.config.trusted_proxies.iter().map(|c| c.to_string()));
    let body = serde_json::json!({
        "client_address": derived.map(|ip| ip.to_string()),
        "rate_limit_key": rate_key.map(|ip| ip.to_string()),
        "tcp_peer": peer.map(|p| p.to_string()),
        "trust_proxy": state.config.trust_proxy,
        "our_proxy_ranges": ranges,
        "x_forwarded_for": all("x-forwarded-for"),
        "forwarded": all("forwarded"),
        "x_real_ip": all("x-real-ip"),
        "rule": "with trust_proxy, the right-most address in X-Forwarded-For (then the TCP peer) that is not in our_proxy_ranges; null means unknown, and open sign-up refuses",
    });
    let text = serde_json::to_string_pretty(&body).map_err(|_| ApiErr::internal())?;
    Ok((
        [
            (header::CONTENT_TYPE, "application/json"),
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
        ],
        text,
    )
        .into_response())
}

fn esc(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

fn ms(v: Option<f64>) -> String {
    v.map(|s| format!("{:.1}", s * 1000.0)).unwrap_or_else(|| "-".into())
}

fn bytes(n: u64) -> String {
    const U: [&str; 5] = ["B", "KiB", "MiB", "GiB", "TiB"];
    let mut v = n as f64;
    let mut i = 0;
    while v >= 1024.0 && i < U.len() - 1 {
        v /= 1024.0;
        i += 1;
    }
    if i == 0 { format!("{n} B") } else { format!("{v:.1} {}", U[i]) }
}

fn duration(secs: u64) -> String {
    let (d, h, m, s) = (secs / 86400, secs % 86400 / 3600, secs % 3600 / 60, secs % 60);
    if d > 0 { format!("{d}d {h}h {m}m") } else if h > 0 { format!("{h}h {m}m") } else { format!("{m}m {s}s") }
}

pub async fn page(State(state): State<AppState>, headers: HeaderMap, Query(q): Query<TokenQuery>) -> Result<Response, ApiErr> {
    admin_ok(&state, &headers, &q)?;
    let g = load_gauges(&state).await?;
    let m = &state.metrics;
    let mut h = String::new();
    let _ = write!(
        h,
        r#"<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Miisiij server health</title><style>
body{{font:14px/1.45 system-ui,-apple-system,sans-serif;margin:24px;color:#1b1b1b;background:#fafaf7}}
h1{{font-size:20px;margin:0 0 4px}}h2{{font-size:15px;margin:28px 0 8px}}p.sub{{color:#666;margin:0 0 16px}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(170px,1fr));gap:10px}}
.tile{{background:#fff;border:1px solid #e3e3dc;border-radius:8px;padding:10px 12px}}
.tile b{{display:block;font-size:20px;font-variant-numeric:tabular-nums}}.tile span{{color:#666;font-size:12px}}
table{{border-collapse:collapse;background:#fff;border:1px solid #e3e3dc;font-variant-numeric:tabular-nums}}
th,td{{padding:5px 10px;border-bottom:1px solid #eee;text-align:right}}th:first-child,td:first-child,th:nth-child(2),td:nth-child(2){{text-align:left}}
th{{background:#f3f3ee;font-weight:600}}.bad{{color:#a4161a}}.ok{{color:#2d6a4f}}
</style></head><body><h1>Miisiij server health</h1><p class="sub">Aggregates only. Version {ver}. Up {up}.</p><div class="grid">"#,
        ver = env!("CARGO_PKG_VERSION"),
        up = duration(m.started.elapsed().as_secs()),
    );
    let tiles: Vec<(String, &str)> = vec![
        (g.accounts.to_string(), "accounts"),
        (g.devices.to_string(), "devices"),
        (g.groups.to_string(), "groups"),
        (state.hub.open_sockets().to_string(), "open sockets"),
        (g.mailbox_items.to_string(), "mailbox depth (items)"),
        (bytes(g.blob_bytes), "stored blobs"),
        (g.blobs.to_string(), "blob count"),
        (format!("{} ({})", g.archives, bytes(g.archive_bytes)), "message archives"),
        (g.key_packages.to_string(), "key packages"),
        (g.open_invites.to_string(), "open invitations"),
        (
            (if !g.open_signup_enabled {
                "off"
            } else if g.accounts >= g.open_signup_max_accounts {
                "on, full"
            } else {
                "on"
            })
            .into(),
            "open sign-up (no invitation)",
        ),
        (format!("{} / {}", g.accounts, g.open_signup_max_accounts), "accounts / open sign-up cap"),
        (g.open_signups_today.to_string(), "open sign-ups today (UTC)"),
        (g.diagnostics.to_string(), "diagnostics uploads"),
        (format!("{:.2}/s", m.request_rate()), "request rate (1 min)"),
        (ms(m.db.quantile(0.5)) + " ms", "DB latency p50"),
        (ms(m.db.quantile(0.99)) + " ms", "DB latency p99"),
        ((if state.config.livekit.is_some() { "yes" } else { "no" }).into(), "LiveKit configured"),
        ((if state.push.is_some() { "APNs" } else { "no" }).into(), "push configured"),
    ];
    for (v, label) in tiles {
        let _ = write!(h, r#"<div class="tile"><b>{}</b><span>{}</span></div>"#, esc(&v), esc(label));
    }
    h.push_str("</div><h2>Routes</h2><table><tr><th>method</th><th>route</th><th>requests</th><th>4xx</th><th>5xx</th><th>error rate</th><th>p50 ms</th><th>p95 ms</th><th>p99 ms</th></tr>");
    m.with_routes(|routes| {
        for ((method, route), s) in routes {
            let total = s.total().max(1);
            let err = s.status_5xx as f64 / total as f64 * 100.0;
            let _ = write!(
                h,
                r#"<tr><td>{}</td><td>{}</td><td>{}</td><td>{}</td><td class="{}">{}</td><td>{:.2}%</td><td>{}</td><td>{}</td><td>{}</td></tr>"#,
                esc(method),
                esc(route),
                s.total(),
                s.status_4xx,
                if s.status_5xx > 0 { "bad" } else { "" },
                s.status_5xx,
                err,
                ms(s.latency.quantile(0.5)),
                ms(s.latency.quantile(0.95)),
                ms(s.latency.quantile(0.99)),
            );
        }
    });
    h.push_str("</table><h2>Housekeeping</h2>");
    let hk = m.housekeeping.lock().unwrap_or_else(|e| e.into_inner()).clone();
    match hk {
        None => h.push_str("<p>Not run yet.</p>"),
        Some(r) => {
            let age = super::now_secs().saturating_sub(r.at_unix);
            let status = match &r.error {
                None => r#"<span class="ok">ok</span>"#.to_string(),
                Some(e) => format!(r#"<span class="bad">failed: {}</span>"#, esc(e)),
            };
            let _ = write!(
                h,
                "<p>Last run {} ago, took {:.0} ms, {}. Removed: {} mailbox items, {} blobs, {} idempotency records, {} link blobs, {} invitations, {} diagnostics uploads, {} empty groups, {} old sign-up counter rows.</p>",
                duration(age),
                r.duration.as_secs_f64() * 1000.0,
                status,
                r.mailbox_items,
                r.blobs,
                r.idempotency_records,
                r.link_blobs,
                r.invites,
                r.diagnostics,
                r.empty_groups,
                r.signup_counts
            );
        }
    }
    let _ = write!(
        h,
        "<h2>Push and sockets</h2><p>{} pushes accepted, {} failed. {} socket frames queued, {} slow sockets closed. {} requests rate-limited.</p></body></html>",
        m.push_sent.load(std::sync::atomic::Ordering::Relaxed),
        m.push_failed.load(std::sync::atomic::Ordering::Relaxed),
        m.ws_frames_sent.load(std::sync::atomic::Ordering::Relaxed),
        m.ws_dropped_slow.load(std::sync::atomic::Ordering::Relaxed),
        m.rate_limited.load(std::sync::atomic::Ordering::Relaxed),
    );
    Ok((
        [
            (header::CONTENT_TYPE, "text/html; charset=utf-8"),
            (header::CONTENT_SECURITY_POLICY, "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'"),
            (header::CACHE_CONTROL, "no-store"),
            (header::REFERRER_POLICY, "no-referrer"),
        ],
        h,
    )
        .into_response())
}
