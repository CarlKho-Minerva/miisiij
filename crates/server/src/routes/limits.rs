//! In-memory token-bucket rate limits, per client IP (public endpoints) and
//! per device (everything else). State is lost on restart, which is fine.

use crate::config::RateLimit;
use std::collections::HashMap;
use std::hash::Hash;
use std::net::IpAddr;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Upper bound on tracked keys; past it, full buckets are pruned at once.
const MAX_KEYS: usize = 100_000;

struct Bucket {
    tokens: f64,
    last: Instant,
}

struct Buckets<K> {
    limit: RateLimit,
    map: Mutex<HashMap<K, Bucket>>,
}

impl<K: Hash + Eq + Clone> Buckets<K> {
    fn new(limit: RateLimit) -> Self {
        Buckets { limit, map: Mutex::new(HashMap::new()) }
    }

    /// Takes one token, or says how many seconds until one is available.
    fn take(&self, key: &K, now: Instant) -> Result<(), u64> {
        let mut m = self.map.lock().unwrap_or_else(|e| e.into_inner());
        if m.len() >= MAX_KEYS && !m.contains_key(key) {
            Self::prune_locked(&mut m, self.limit, now);
        }
        let b = m.entry(key.clone()).or_insert(Bucket { tokens: self.limit.burst as f64, last: now });
        let elapsed = now.saturating_duration_since(b.last).as_secs_f64();
        b.tokens = (b.tokens + elapsed * self.limit.per_sec).min(self.limit.burst as f64);
        b.last = now;
        if b.tokens >= 1.0 {
            b.tokens -= 1.0;
            Ok(())
        } else {
            let wait = ((1.0 - b.tokens) / self.limit.per_sec.max(1e-9)).ceil() as u64;
            Err(wait.max(1))
        }
    }

    fn prune_locked(m: &mut HashMap<K, Bucket>, limit: RateLimit, now: Instant) {
        let full_after = Duration::from_secs_f64(limit.burst as f64 / limit.per_sec.max(1e-9));
        m.retain(|_, b| now.saturating_duration_since(b.last) < full_after);
    }

    fn prune(&self, now: Instant) {
        let mut m = self.map.lock().unwrap_or_else(|e| e.into_inner());
        Self::prune_locked(&mut m, self.limit, now);
    }
}

pub struct Limiter {
    ip: Buckets<IpAddr>,
    device: Buckets<String>,
}

impl Limiter {
    pub fn new(public: RateLimit, device: RateLimit) -> Self {
        Limiter { ip: Buckets::new(public), device: Buckets::new(device) }
    }

    pub fn check_ip(&self, ip: IpAddr) -> Result<(), u64> {
        self.ip.take(&ip, Instant::now())
    }

    pub fn check_device(&self, device_id: &str) -> Result<(), u64> {
        self.device.take(&device_id.to_string(), Instant::now())
    }

    /// Drops buckets that have refilled completely (they carry no state).
    pub fn prune(&self) {
        let now = Instant::now();
        self.ip.prune(now);
        self.device.prune(now);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bucket_allows_burst_then_refills() {
        let b = Buckets::new(RateLimit { burst: 3, per_sec: 1.0 });
        let t0 = Instant::now();
        assert!(b.take(&1, t0).is_ok());
        assert!(b.take(&1, t0).is_ok());
        assert!(b.take(&1, t0).is_ok());
        assert_eq!(b.take(&1, t0), Err(1));
        assert!(b.take(&2, t0).is_ok(), "keys are independent");
        assert!(b.take(&1, t0 + Duration::from_millis(1100)).is_ok());
        assert!(b.take(&1, t0 + Duration::from_millis(1100)).is_err());
    }

    #[test]
    fn prune_drops_only_full_buckets() {
        let b = Buckets::new(RateLimit { burst: 2, per_sec: 1.0 });
        let t0 = Instant::now();
        b.take(&1, t0).unwrap();
        b.take(&2, t0 + Duration::from_secs(5)).unwrap();
        b.prune(t0 + Duration::from_secs(6));
        let m = b.map.lock().unwrap();
        assert!(!m.contains_key(&1));
        assert!(m.contains_key(&2));
    }
}
