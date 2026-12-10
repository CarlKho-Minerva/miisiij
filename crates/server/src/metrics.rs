//! Aggregate, privacy-preserving telemetry: request counts and latency per
//! route template, database latency, housekeeping results. Nothing here is
//! keyed by user, device, group or IP address.

use std::collections::{BTreeMap, VecDeque};
use std::fmt::Write as _;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Upper bounds of the latency buckets, in seconds.
const BUCKETS: [f64; 15] = [
    0.0005, 0.001, 0.002, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0,
];

/// A fixed-bucket latency histogram (Prometheus style).
pub struct Histogram {
    counts: [AtomicU64; BUCKETS.len() + 1],
    sum_micros: AtomicU64,
}

impl Default for Histogram {
    fn default() -> Self {
        Histogram { counts: std::array::from_fn(|_| AtomicU64::new(0)), sum_micros: AtomicU64::new(0) }
    }
}

impl Histogram {
    pub fn observe(&self, d: Duration) {
        let s = d.as_secs_f64();
        let i = BUCKETS.iter().position(|b| s <= *b).unwrap_or(BUCKETS.len());
        self.counts[i].fetch_add(1, Ordering::Relaxed);
        self.sum_micros.fetch_add(d.as_micros() as u64, Ordering::Relaxed);
    }

    fn snapshot(&self) -> ([u64; BUCKETS.len() + 1], u64) {
        (std::array::from_fn(|i| self.counts[i].load(Ordering::Relaxed)), self.sum_micros.load(Ordering::Relaxed))
    }

    pub fn count(&self) -> u64 {
        self.snapshot().0.iter().sum()
    }

    /// Estimated quantile in seconds (linear inside the bucket), or None
    /// when nothing was observed.
    pub fn quantile(&self, q: f64) -> Option<f64> {
        let (counts, _) = self.snapshot();
        let total: u64 = counts.iter().sum();
        if total == 0 {
            return None;
        }
        let rank = q * total as f64;
        let mut seen = 0u64;
        for (i, c) in counts.iter().enumerate() {
            if *c == 0 {
                continue;
            }
            if (seen + c) as f64 >= rank {
                let lo = if i == 0 { 0.0 } else { BUCKETS[i - 1] };
                let hi = if i < BUCKETS.len() { BUCKETS[i] } else { BUCKETS[BUCKETS.len() - 1] * 2.0 };
                let frac = ((rank - seen as f64) / *c as f64).clamp(0.0, 1.0);
                return Some(lo + (hi - lo) * frac);
            }
            seen += c;
        }
        Some(BUCKETS[BUCKETS.len() - 1])
    }

    fn write_prometheus(&self, out: &mut String, name: &str, labels: &str) {
        let (counts, sum) = self.snapshot();
        let sep = if labels.is_empty() { "" } else { "," };
        let mut cum = 0u64;
        for (i, b) in BUCKETS.iter().enumerate() {
            cum += counts[i];
            let _ = writeln!(out, "{name}_bucket{{{labels}{sep}le=\"{b}\"}} {cum}");
        }
        cum += counts[BUCKETS.len()];
        let _ = writeln!(out, "{name}_bucket{{{labels}{sep}le=\"+Inf\"}} {cum}");
        let lb = if labels.is_empty() { String::new() } else { format!("{{{labels}}}") };
        let _ = writeln!(out, "{name}_sum{lb} {}", sum as f64 / 1e6);
        let _ = writeln!(out, "{name}_count{lb} {cum}");
    }
}

#[derive(Default)]
pub struct RouteStats {
    pub status_2xx: u64,
    pub status_3xx: u64,
    pub status_4xx: u64,
    pub status_5xx: u64,
    pub latency: Histogram,
}

impl RouteStats {
    pub fn total(&self) -> u64 {
        self.status_2xx + self.status_3xx + self.status_4xx + self.status_5xx
    }
}

/// What the last housekeeping pass removed.
#[derive(Clone, Debug, Default)]
pub struct HousekeepingReport {
    pub at_unix: u64,
    pub duration: Duration,
    pub mailbox_items: u64,
    pub blobs: u64,
    pub idempotency_records: u64,
    pub link_blobs: u64,
    pub invites: u64,
    pub diagnostics: u64,
    pub empty_groups: u64,
    pub signup_counts: u64,
    /// Archive files no row pointed at (never a current archive).
    pub archive_orphans: u64,
    pub error: Option<String>,
}

/// Counts computed from the database at scrape time.
#[derive(Clone, Debug, Default)]
pub struct Gauges {
    pub accounts: u64,
    pub devices: u64,
    pub groups: u64,
    pub mailbox_items: u64,
    pub blobs: u64,
    pub blob_bytes: u64,
    /// Accounts with a stored message archive, and the bytes they take.
    pub archives: u64,
    pub archive_bytes: u64,
    pub diagnostics: u64,
    pub key_packages: u64,
    pub open_invites: u64,
    /// Accounts made today (UTC) without an invitation.
    pub open_signups_today: u64,
    /// From the configuration, not the database: whether the switch is on,
    /// and the account cap it stops at.
    pub open_signup_enabled: bool,
    pub open_signup_max_accounts: u64,
}

pub struct Metrics {
    pub started: Instant,
    /// Keyed by (method, route template).
    routes: Mutex<BTreeMap<(String, String), RouteStats>>,
    pub db: Histogram,
    /// Requests per whole second, for the last 60 seconds.
    recent: Mutex<VecDeque<(u64, u64)>>,
    pub housekeeping: Mutex<Option<HousekeepingReport>>,
    pub push_sent: AtomicU64,
    pub push_failed: AtomicU64,
    pub ws_frames_sent: AtomicU64,
    pub ws_dropped_slow: AtomicU64,
    pub rate_limited: AtomicU64,
}

impl Default for Metrics {
    fn default() -> Self {
        Metrics {
            started: Instant::now(),
            routes: Mutex::new(BTreeMap::new()),
            db: Histogram::default(),
            recent: Mutex::new(VecDeque::new()),
            housekeeping: Mutex::new(None),
            push_sent: AtomicU64::new(0),
            push_failed: AtomicU64::new(0),
            ws_frames_sent: AtomicU64::new(0),
            ws_dropped_slow: AtomicU64::new(0),
            rate_limited: AtomicU64::new(0),
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl Metrics {
    pub fn record_request(&self, method: &str, route: &str, status: u16, latency: Duration) {
        {
            let mut routes = lock(&self.routes);
            let s = routes.entry((method.to_string(), route.to_string())).or_default();
            match status {
                200..=299 | 101 => s.status_2xx += 1,
                300..=399 => s.status_3xx += 1,
                400..=499 => s.status_4xx += 1,
                _ => s.status_5xx += 1,
            }
            s.latency.observe(latency);
        }
        let sec = self.started.elapsed().as_secs();
        let mut recent = lock(&self.recent);
        match recent.back_mut() {
            Some((s, c)) if *s == sec => *c += 1,
            _ => recent.push_back((sec, 1)),
        }
        while recent.front().is_some_and(|(s, _)| *s + 60 < sec) {
            recent.pop_front();
        }
    }

    /// Mean requests per second over the last minute (or the uptime, if
    /// shorter).
    pub fn request_rate(&self) -> f64 {
        let now = self.started.elapsed().as_secs();
        let recent = lock(&self.recent);
        let n: u64 = recent.iter().filter(|(s, _)| *s + 60 >= now).map(|(_, c)| c).sum();
        let window = now.clamp(1, 60) as f64;
        n as f64 / window
    }

    pub fn with_routes<R>(&self, f: impl FnOnce(&BTreeMap<(String, String), RouteStats>) -> R) -> R {
        f(&lock(&self.routes))
    }

    pub fn prometheus(&self, g: &Gauges, open_sockets: u64, livekit: bool, apns: bool) -> String {
        let mut o = String::new();
        let gauge = |o: &mut String, name: &str, help: &str, v: f64| {
            let _ = writeln!(o, "# HELP {name} {help}\n# TYPE {name} gauge\n{name} {v}");
        };
        gauge(&mut o, "miisiij_uptime_seconds", "Seconds since start", self.started.elapsed().as_secs_f64());
        gauge(&mut o, "miisiij_accounts", "Registered accounts", g.accounts as f64);
        gauge(&mut o, "miisiij_devices", "Active devices", g.devices as f64);
        gauge(&mut o, "miisiij_groups", "Groups with routing state", g.groups as f64);
        gauge(&mut o, "miisiij_ws_connections", "Open WebSocket connections", open_sockets as f64);
        gauge(&mut o, "miisiij_mailbox_items", "Stored, unacknowledged mailbox items", g.mailbox_items as f64);
        gauge(&mut o, "miisiij_blobs", "Stored blobs", g.blobs as f64);
        gauge(&mut o, "miisiij_blob_bytes", "Bytes of stored blobs", g.blob_bytes as f64);
        gauge(&mut o, "miisiij_archives", "Accounts with a stored message archive", g.archives as f64);
        gauge(&mut o, "miisiij_archive_bytes", "Bytes of stored message archives", g.archive_bytes as f64);
        gauge(&mut o, "miisiij_key_packages", "Stored key packages", g.key_packages as f64);
        gauge(&mut o, "miisiij_open_invites", "Invitations still usable", g.open_invites as f64);
        gauge(&mut o, "miisiij_diagnostics_uploads", "Stored client diagnostics uploads", g.diagnostics as f64);
        gauge(&mut o, "miisiij_open_signup_enabled", "1 when the owner has turned open sign-up on", g.open_signup_enabled as u8 as f64);
        gauge(
            &mut o,
            "miisiij_open_signup_available",
            "1 when a person without an invitation could register now (switch on, cap not reached)",
            (g.open_signup_enabled && g.accounts < g.open_signup_max_accounts) as u8 as f64,
        );
        gauge(&mut o, "miisiij_open_signup_max_accounts", "Account total at which open sign-up stops", g.open_signup_max_accounts as f64);
        gauge(&mut o, "miisiij_open_signups_today", "Accounts made today (UTC) without an invitation", g.open_signups_today as f64);
        gauge(&mut o, "miisiij_livekit_configured", "1 when calls are enabled", livekit as u8 as f64);
        gauge(&mut o, "miisiij_apns_configured", "1 when APNs push is enabled", apns as u8 as f64);
        gauge(&mut o, "miisiij_request_rate", "Requests per second over the last minute", self.request_rate());

        let counter = |o: &mut String, name: &str, help: &str, v: u64| {
            let _ = writeln!(o, "# HELP {name} {help}\n# TYPE {name} counter\n{name} {v}");
        };
        counter(&mut o, "miisiij_push_sent_total", "Push notifications accepted by the provider", self.push_sent.load(Ordering::Relaxed));
        counter(&mut o, "miisiij_push_failed_total", "Push notifications that failed", self.push_failed.load(Ordering::Relaxed));
        counter(&mut o, "miisiij_ws_frames_sent_total", "Frames queued to WebSockets", self.ws_frames_sent.load(Ordering::Relaxed));
        counter(&mut o, "miisiij_ws_dropped_slow_total", "WebSockets closed because they fell behind", self.ws_dropped_slow.load(Ordering::Relaxed));
        counter(&mut o, "miisiij_rate_limited_total", "Requests refused by the rate limiter", self.rate_limited.load(Ordering::Relaxed));

        let _ = writeln!(o, "# HELP miisiij_http_requests_total Requests by route template and status class\n# TYPE miisiij_http_requests_total counter");
        self.with_routes(|routes| {
            for ((m, r), s) in routes {
                for (class, n) in [("2xx", s.status_2xx), ("3xx", s.status_3xx), ("4xx", s.status_4xx), ("5xx", s.status_5xx)] {
                    if n > 0 {
                        let _ = writeln!(o, "miisiij_http_requests_total{{method=\"{m}\",route=\"{r}\",status=\"{class}\"}} {n}");
                    }
                }
            }
            let _ = writeln!(o, "# HELP miisiij_http_request_duration_seconds Request latency by route template\n# TYPE miisiij_http_request_duration_seconds histogram");
            for ((m, r), s) in routes {
                s.latency.write_prometheus(&mut o, "miisiij_http_request_duration_seconds", &format!("method=\"{m}\",route=\"{r}\""));
            }
        });
        let _ = writeln!(o, "# HELP miisiij_db_duration_seconds Database call latency, including the wait for the connection\n# TYPE miisiij_db_duration_seconds histogram");
        self.db.write_prometheus(&mut o, "miisiij_db_duration_seconds", "");

        if let Some(h) = lock(&self.housekeeping).clone() {
            gauge(&mut o, "miisiij_housekeeping_last_run_timestamp", "Unix time of the last housekeeping pass", h.at_unix as f64);
            gauge(&mut o, "miisiij_housekeeping_last_duration_seconds", "Duration of the last housekeeping pass", h.duration.as_secs_f64());
            gauge(&mut o, "miisiij_housekeeping_last_ok", "1 when the last housekeeping pass succeeded", h.error.is_none() as u8 as f64);
            let _ = writeln!(o, "# HELP miisiij_housekeeping_last_removed Items removed by the last housekeeping pass\n# TYPE miisiij_housekeeping_last_removed gauge");
            for (k, v) in [
                ("mailbox_items", h.mailbox_items),
                ("blobs", h.blobs),
                ("idempotency_records", h.idempotency_records),
                ("link_blobs", h.link_blobs),
                ("invites", h.invites),
                ("diagnostics", h.diagnostics),
                ("empty_groups", h.empty_groups),
                ("signup_counts", h.signup_counts),
            ] {
                let _ = writeln!(o, "miisiij_housekeeping_last_removed{{kind=\"{k}\"}} {v}");
            }
        }
        o
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quantiles_are_inside_the_right_bucket() {
        let h = Histogram::default();
        for _ in 0..90 {
            h.observe(Duration::from_micros(800));
        }
        for _ in 0..10 {
            h.observe(Duration::from_millis(40));
        }
        let p50 = h.quantile(0.5).unwrap();
        assert!(p50 > 0.0005 && p50 <= 0.001, "{p50}");
        let p99 = h.quantile(0.99).unwrap();
        assert!(p99 > 0.025 && p99 <= 0.05, "{p99}");
        assert_eq!(h.count(), 100);
    }

    #[test]
    fn prometheus_has_route_templates_only() {
        let m = Metrics::default();
        m.record_request("GET", "/v1/users/{user_id}", 200, Duration::from_millis(3));
        m.record_request("GET", "/v1/users/{user_id}", 404, Duration::from_millis(3));
        let text = m.prometheus(&Gauges::default(), 0, false, false);
        assert!(text.contains("route=\"/v1/users/{user_id}\",status=\"2xx\"} 1"));
        assert!(text.contains("route=\"/v1/users/{user_id}\",status=\"4xx\"} 1"));
    }
}
