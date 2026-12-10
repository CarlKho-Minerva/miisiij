//! Content-free push wake-ups through APNs (HTTP/2, ES256 provider token).
//!
//! A push never carries conversation data: a message push says only
//! "New message", a call push carries only `{"miisiij":"call"}`. FCM is not
//! implemented.

use crate::config::ApnsConfig;
use crate::db::Db;
use crate::metrics::Metrics;
use anyhow::Context;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use miisiij_proto::Notify;
use p256::ecdsa::signature::Signer;
use p256::ecdsa::{Signature, SigningKey};
use p256::pkcs8::DecodePrivateKey;
use rusqlite::params;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Apple accepts a provider token for an hour and rejects refreshing more
/// often than every 20 minutes; reuse one for 50.
const TOKEN_REUSE_SECS: u64 = 50 * 60;

pub struct ApnsSigner {
    key: SigningKey,
    key_id: String,
    team_id: String,
    cached: Mutex<Option<(u64, String)>>,
}

impl ApnsSigner {
    pub fn from_pem(pem: &str, key_id: &str, team_id: &str) -> anyhow::Result<Self> {
        let key = SigningKey::from_pkcs8_pem(pem).context("APNs key is not a PKCS#8 P-256 private key")?;
        Ok(ApnsSigner { key, key_id: key_id.to_string(), team_id: team_id.to_string(), cached: Mutex::new(None) })
    }

    pub fn load(cfg: &ApnsConfig) -> anyhow::Result<Self> {
        let pem = std::fs::read_to_string(&cfg.key_path)
            .with_context(|| format!("reading APNs key {}", cfg.key_path.display()))?;
        Self::from_pem(&pem, &cfg.key_id, &cfg.team_id)
    }

    /// A fresh ES256 provider token for `iat = now_unix`.
    pub fn make_jwt(&self, now_unix: u64) -> String {
        let header = serde_json::json!({ "alg": "ES256", "kid": self.key_id });
        let claims = serde_json::json!({ "iss": self.team_id, "iat": now_unix });
        let signing_input = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(header.to_string()),
            URL_SAFE_NO_PAD.encode(claims.to_string())
        );
        let sig: Signature = self.key.sign(signing_input.as_bytes());
        format!("{signing_input}.{}", URL_SAFE_NO_PAD.encode(sig.to_bytes()))
    }

    /// The cached provider token, renewed when older than 50 minutes.
    pub fn provider_token(&self, now_unix: u64) -> String {
        let mut c = self.cached.lock().unwrap_or_else(|e| e.into_inner());
        match &*c {
            Some((iat, t)) if now_unix.saturating_sub(*iat) < TOKEN_REUSE_SECS => t.clone(),
            _ => {
                let t = self.make_jwt(now_unix);
                *c = Some((now_unix, t.clone()));
                t
            }
        }
    }
}

/// A device's registered push target, as stored from `PUT /v1/push`.
#[derive(Clone, Debug, Default)]
pub struct PushTarget {
    pub device_id: String,
    pub platform: String,
    pub environment: Option<String>,
    pub apns_token: Option<String>,
    pub apns_voip_token: Option<String>,
    pub bundle_id: Option<String>,
}

/// One HTTP/2 request to APNs, fully built.
#[derive(Clone, Debug, PartialEq)]
pub struct ApnsRequest {
    pub url: String,
    pub headers: Vec<(&'static str, String)>,
    pub body: Vec<u8>,
    /// Which stored token this request uses, so a rejected one can be cleared.
    pub voip: bool,
}

pub fn apns_host(environment: Option<&str>) -> &'static str {
    match environment {
        Some("development") => "api.sandbox.push.apple.com",
        _ => "api.push.apple.com",
    }
}

/// Builds the request for one device, or None when the device has no token
/// for this kind of wake-up.
pub fn build_request(
    notify: Notify,
    target: &PushTarget,
    default_bundle: Option<&str>,
    provider_token: &str,
    now_unix: u64,
) -> Option<ApnsRequest> {
    if target.platform != "ios" {
        return None;
    }
    let bundle = target.bundle_id.as_deref().or(default_bundle)?;
    let host = apns_host(target.environment.as_deref());
    let auth = format!("bearer {provider_token}");
    match notify {
        Notify::None => None,
        Notify::Message => {
            let token = target.apns_token.as_deref()?;
            let body = serde_json::json!({
                "aps": {
                    "alert": { "body": "New message" },
                    "sound": "default",
                    "mutable-content": 1,
                    "content-available": 1
                }
            });
            Some(ApnsRequest {
                url: format!("https://{host}/3/device/{token}"),
                headers: vec![
                    ("authorization", auth),
                    ("apns-push-type", "alert".into()),
                    ("apns-topic", bundle.to_string()),
                    ("apns-priority", "10".into()),
                    ("apns-collapse-id", "miisiij-message".into()),
                    ("apns-expiration", (now_unix + 7 * 24 * 3600).to_string()),
                ],
                body: body.to_string().into_bytes(),
                voip: false,
            })
        }
        Notify::Call => {
            let token = target.apns_voip_token.as_deref()?;
            Some(ApnsRequest {
                url: format!("https://{host}/3/device/{token}"),
                headers: vec![
                    ("authorization", auth),
                    ("apns-push-type", "voip".into()),
                    ("apns-topic", format!("{bundle}.voip")),
                    ("apns-priority", "10".into()),
                    // A ring that cannot be delivered now is worthless later.
                    ("apns-expiration", "0".into()),
                ],
                body: br#"{"miisiij":"call"}"#.to_vec(),
                voip: true,
            })
        }
    }
}

pub struct PushJob {
    pub device_ids: Vec<String>,
    pub notify: Notify,
}

/// Handle for queuing wake-ups. Jobs are dropped when the queue is full: a
/// push is a best-effort hint, the mailbox is the source of truth.
#[derive(Clone)]
pub struct PushQueue {
    tx: mpsc::Sender<PushJob>,
}

impl PushQueue {
    pub fn enqueue(&self, job: PushJob) {
        if job.device_ids.is_empty() || job.notify == Notify::None {
            return;
        }
        let _ = self.tx.try_send(job);
    }
}

/// Starts the APNs worker. Returns the queue handle.
pub fn start(
    cfg: &ApnsConfig,
    db: Db,
    metrics: Arc<Metrics>,
    shutdown: CancellationToken,
) -> anyhow::Result<PushQueue> {
    let signer = Arc::new(ApnsSigner::load(cfg)?);
    let client = reqwest::Client::builder()
        .http2_prior_knowledge()
        .timeout(Duration::from_secs(15))
        .build()
        .context("building the APNs HTTP/2 client")?;
    let (tx, mut rx) = mpsc::channel::<PushJob>(10_000);
    let default_bundle = cfg.default_bundle_id.clone();
    tokio::spawn(async move {
        loop {
            let job = tokio::select! {
                j = rx.recv() => match j { Some(j) => j, None => return },
                _ = shutdown.cancelled() => return,
            };
            let ids = job.device_ids;
            let targets = match db.call(move |c| load_targets(c, &ids)).await {
                Ok(t) => t,
                Err(e) => {
                    tracing::warn!(error = %e, "push: loading targets failed");
                    continue;
                }
            };
            let now = crate::routes::now_secs();
            let token = signer.provider_token(now);
            let sends = targets.iter().filter_map(|t| {
                let req = build_request(job.notify, t, default_bundle.as_deref(), &token, now)?;
                Some(send_one(&client, req, t.device_id.clone()))
            });
            let results = futures_util::future::join_all(sends).await;
            for (device_id, voip, outcome) in results {
                match outcome {
                    Outcome::Sent => {
                        metrics.push_sent.fetch_add(1, Ordering::Relaxed);
                    }
                    Outcome::BadToken => {
                        metrics.push_failed.fetch_add(1, Ordering::Relaxed);
                        let _ = db.call(move |c| clear_token(c, &device_id, voip)).await;
                    }
                    Outcome::Failed(why) => {
                        metrics.push_failed.fetch_add(1, Ordering::Relaxed);
                        tracing::warn!(reason = %why, "push: APNs did not accept a notification");
                    }
                }
            }
        }
    });
    Ok(PushQueue { tx })
}

enum Outcome {
    Sent,
    BadToken,
    Failed(String),
}

async fn send_one(client: &reqwest::Client, req: ApnsRequest, device_id: String) -> (String, bool, Outcome) {
    let mut rb = client.post(&req.url).body(req.body.clone());
    for (k, v) in &req.headers {
        rb = rb.header(*k, v);
    }
    let outcome = match rb.send().await {
        Ok(resp) if resp.status().is_success() => Outcome::Sent,
        Ok(resp) => {
            let status = resp.status().as_u16();
            let reason = resp
                .bytes()
                .await
                .ok()
                .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
                .and_then(|v| v.get("reason").and_then(|r| r.as_str()).map(str::to_string))
                .unwrap_or_default();
            if status == 410 || matches!(reason.as_str(), "BadDeviceToken" | "Unregistered" | "DeviceTokenNotForTopic") {
                Outcome::BadToken
            } else {
                Outcome::Failed(format!("{status} {reason}"))
            }
        }
        Err(e) => Outcome::Failed(e.without_url().to_string()),
    };
    (device_id, req.voip, outcome)
}

fn load_targets(c: &mut rusqlite::Connection, ids: &[String]) -> rusqlite::Result<Vec<PushTarget>> {
    let mut st = c.prepare_cached(
        "SELECT platform, environment, apns_token, apns_voip_token, bundle_id FROM push_tokens WHERE device_id = ?1",
    )?;
    let mut out = Vec::new();
    for id in ids {
        let mut rows = st.query(params![id])?;
        if let Some(r) = rows.next()? {
            out.push(PushTarget {
                device_id: id.clone(),
                platform: r.get(0)?,
                environment: r.get(1)?,
                apns_token: r.get(2)?,
                apns_voip_token: r.get(3)?,
                bundle_id: r.get(4)?,
            });
        }
    }
    Ok(out)
}

fn clear_token(c: &mut rusqlite::Connection, device_id: &str, voip: bool) -> rusqlite::Result<usize> {
    let col = if voip { "apns_voip_token" } else { "apns_token" };
    c.execute(&format!("UPDATE push_tokens SET {col} = NULL WHERE device_id = ?1"), params![device_id])
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::signature::Verifier;
    use p256::ecdsa::VerifyingKey;
    use p256::pkcs8::{EncodePrivateKey, LineEnding};

    fn signer() -> (ApnsSigner, VerifyingKey) {
        let sk = SigningKey::random(&mut rand::rngs::OsRng);
        let pem = sk.to_pkcs8_pem(LineEnding::LF).unwrap();
        let vk = *sk.verifying_key();
        (ApnsSigner::from_pem(&pem, "KEYID12345", "TEAMID6789").unwrap(), vk)
    }

    fn part(s: &str) -> serde_json::Value {
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(s).unwrap()).unwrap()
    }

    #[test]
    fn provider_token_is_valid_es256() {
        let (s, vk) = signer();
        let jwt = s.make_jwt(1_700_000_000);
        let parts: Vec<&str> = jwt.split('.').collect();
        assert_eq!(parts.len(), 3);
        let h = part(parts[0]);
        assert_eq!(h["alg"], "ES256");
        assert_eq!(h["kid"], "KEYID12345");
        let c = part(parts[1]);
        assert_eq!(c["iss"], "TEAMID6789");
        assert_eq!(c["iat"], 1_700_000_000u64);
        let sig_bytes = URL_SAFE_NO_PAD.decode(parts[2]).unwrap();
        assert_eq!(sig_bytes.len(), 64, "JWS ES256 uses the raw r||s form");
        let sig = Signature::from_slice(&sig_bytes).unwrap();
        vk.verify(format!("{}.{}", parts[0], parts[1]).as_bytes(), &sig).unwrap();
    }

    #[test]
    fn provider_token_is_cached_then_renewed() {
        let (s, _) = signer();
        let a = s.provider_token(1000);
        assert_eq!(s.provider_token(1000 + 49 * 60), a);
        assert_ne!(s.provider_token(1000 + 51 * 60), a);
    }

    #[test]
    fn bad_key_is_rejected() {
        assert!(ApnsSigner::from_pem("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", "k", "t").is_err());
    }

    fn target() -> PushTarget {
        PushTarget {
            device_id: "d00".into(),
            platform: "ios".into(),
            environment: Some("development".into()),
            apns_token: Some("aabbcc".into()),
            apns_voip_token: Some("ddeeff".into()),
            bundle_id: Some("com.example.miisiij".into()),
        }
    }

    fn header<'a>(r: &'a ApnsRequest, k: &str) -> &'a str {
        r.headers.iter().find(|(n, _)| *n == k).map(|(_, v)| v.as_str()).unwrap()
    }

    #[test]
    fn message_push_is_generic_alert() {
        let r = build_request(Notify::Message, &target(), None, "JWT", 100).unwrap();
        assert_eq!(r.url, "https://api.sandbox.push.apple.com/3/device/aabbcc");
        assert_eq!(header(&r, "authorization"), "bearer JWT");
        assert_eq!(header(&r, "apns-push-type"), "alert");
        assert_eq!(header(&r, "apns-topic"), "com.example.miisiij");
        let body: serde_json::Value = serde_json::from_slice(&r.body).unwrap();
        assert_eq!(body["aps"]["alert"]["body"], "New message");
        assert_eq!(body.as_object().unwrap().len(), 1, "nothing but aps");
        assert!(!r.voip);
    }

    #[test]
    fn call_push_is_voip_with_marker_only() {
        let mut t = target();
        t.environment = Some("production".into());
        let r = build_request(Notify::Call, &t, None, "JWT", 100).unwrap();
        assert_eq!(r.url, "https://api.push.apple.com/3/device/ddeeff");
        assert_eq!(header(&r, "apns-push-type"), "voip");
        assert_eq!(header(&r, "apns-topic"), "com.example.miisiij.voip");
        assert_eq!(r.body, br#"{"miisiij":"call"}"#);
        assert!(r.voip);
    }

    #[test]
    fn no_request_without_token_platform_or_topic() {
        assert!(build_request(Notify::None, &target(), None, "J", 0).is_none());
        let mut t = target();
        t.apns_voip_token = None;
        assert!(build_request(Notify::Call, &t, None, "J", 0).is_none());
        let mut t = target();
        t.platform = "android".into();
        assert!(build_request(Notify::Message, &t, None, "J", 0).is_none());
        let mut t = target();
        t.bundle_id = None;
        assert!(build_request(Notify::Message, &t, None, "J", 0).is_none());
        assert_eq!(
            header(&build_request(Notify::Message, &t, Some("org.x"), "J", 0).unwrap(), "apns-topic"),
            "org.x"
        );
    }
}
