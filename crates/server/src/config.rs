//! Server settings, read from environment variables.

use anyhow::{bail, Context};
use std::fmt;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};

/// A token bucket: `burst` requests at once, refilled at `per_sec`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RateLimit {
    pub burst: u32,
    pub per_sec: f64,
}

#[derive(Clone)]
pub struct LiveKitConfig {
    pub url: String,
    pub api_key: String,
    pub api_secret: String,
}

#[derive(Clone)]
pub struct ApnsConfig {
    /// Path of the `.p8` provider key (PKCS#8 PEM, P-256).
    pub key_path: PathBuf,
    pub key_id: String,
    pub team_id: String,
    /// Topic used when a device registered no bundle id.
    pub default_bundle_id: Option<String>,
}

#[derive(Clone)]
pub struct Config {
    pub data_dir: PathBuf,
    pub listen: SocketAddr,
    pub public_url: Option<String>,
    pub max_blob_bytes: u64,
    /// Total bytes of attachments the server will hold. Uploads beyond it
    /// are refused, so attachments can never fill the disk.
    pub blob_quota_bytes: u64,
    pub livekit: Option<LiveKitConfig>,
    pub web_dir: Option<PathBuf>,
    pub admin_token: Option<String>,
    pub trust_proxy: bool,
    pub cors_origins: Vec<String>,
    pub apns: Option<ApnsConfig>,
    /// Per client IP, for the unauthenticated `/v1` endpoints.
    pub rate_public: RateLimit,
    /// Per device, for authenticated endpoints.
    pub rate_device: RateLimit,
    /// How often housekeeping runs.
    pub housekeeping_every: std::time::Duration,
    /// Accounts without an invitation. Off unless the owner turns it on.
    pub open_signup: OpenSignup,
    /// The most attachment bytes one account may have stored at a time, so
    /// one person cannot fill the shared total. 0 means no per-account limit.
    pub blob_quota_per_user_bytes: u64,
    /// Ranges that count as our own proxies when reading `X-Forwarded-For`,
    /// on top of loopback, private and link-local (see client_addr.rs).
    pub trusted_proxies: Vec<crate::client_addr::Cidr>,
    /// Who can find whom by exact username.
    pub user_lookup: UserLookup,
    /// Largest message archive one account may store. 0 means this server
    /// keeps no archives. Separate from the attachment allowance.
    pub archive_max_bytes: u64,
}

/// `GET /v1/users/lookup`: who may find a person by username.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UserLookup {
    /// Any account can look up any username (the first behaviour).
    Anyone,
    /// Only someone who already shares a conversation with that person, or
    /// the person themselves. Anyone else gets the answer a missing
    /// username gets.
    Shared,
}

/// The door for people who arrive without an invitation.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct OpenSignup {
    pub enabled: bool,
    /// Open sign-up stops when the server holds this many accounts in total.
    /// Invitations still work past it.
    pub max_accounts: u64,
    /// New accounts without an invitation per client address per day (UTC).
    pub per_ip_per_day: u32,
}

impl Default for OpenSignup {
    fn default() -> Self {
        OpenSignup {
            enabled: false,
            max_accounts: DEFAULT_OPEN_SIGNUP_MAX_ACCOUNTS,
            per_ip_per_day: DEFAULT_OPEN_SIGNUP_PER_IP_PER_DAY,
        }
    }
}

pub const DEFAULT_LISTEN: &str = "127.0.0.1:7480";
pub const DEFAULT_MAX_BLOB_BYTES: u64 = 104_857_600;
pub const DEFAULT_BLOB_QUOTA_BYTES: u64 = 5 * 1024 * 1024 * 1024;
pub const DEFAULT_BLOB_QUOTA_PER_USER_BYTES: u64 = 300 * 1024 * 1024;
pub const DEFAULT_OPEN_SIGNUP_MAX_ACCOUNTS: u64 = 300;
pub const DEFAULT_OPEN_SIGNUP_PER_IP_PER_DAY: u32 = 5;
pub const DEFAULT_ARCHIVE_MAX_BYTES: u64 = 64 * 1024 * 1024;

/// "1", "true", "on" or "yes" is on; "0", "false", "off" or "no" is off.
/// Anything else is a mistake worth stopping for.
fn parse_switch(name: &str, v: &str) -> anyhow::Result<bool> {
    match v.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "on" | "yes" => Ok(true),
        "0" | "false" | "off" | "no" => Ok(false),
        _ => bail!("{name} must be 1 or 0"),
    }
}

impl Config {
    /// Defaults for everything, with the given data directory.
    pub fn for_data_dir(path: impl AsRef<Path>) -> Self {
        Config {
            data_dir: path.as_ref().to_path_buf(),
            listen: DEFAULT_LISTEN.parse().expect("valid default address"),
            public_url: None,
            max_blob_bytes: DEFAULT_MAX_BLOB_BYTES,
            blob_quota_bytes: DEFAULT_BLOB_QUOTA_BYTES,
            livekit: None,
            web_dir: None,
            admin_token: None,
            trust_proxy: false,
            cors_origins: Vec::new(),
            apns: None,
            rate_public: RateLimit { burst: 100, per_sec: 2.0 },
            rate_device: RateLimit { burst: 1000, per_sec: 100.0 },
            housekeeping_every: std::time::Duration::from_secs(600),
            open_signup: OpenSignup::default(),
            blob_quota_per_user_bytes: DEFAULT_BLOB_QUOTA_PER_USER_BYTES,
            trusted_proxies: Vec::new(),
            user_lookup: UserLookup::Anyone,
            archive_max_bytes: DEFAULT_ARCHIVE_MAX_BYTES,
        }
    }

    pub fn from_env() -> anyhow::Result<Self> {
        Self::from_lookup(|k| std::env::var(k).ok().filter(|v| !v.is_empty()))
    }

    /// Same as `from_env`, with the variables supplied by `get`.
    pub fn from_lookup(get: impl Fn(&str) -> Option<String>) -> anyhow::Result<Self> {
        let mut c = Config::for_data_dir(get("MIISIIJ_DATA_DIR").unwrap_or_else(|| "./data".into()));
        if let Some(v) = get("MIISIIJ_LISTEN") {
            c.listen = v.parse().with_context(|| "MIISIIJ_LISTEN is not a socket address")?;
        }
        c.public_url = get("MIISIIJ_PUBLIC_URL").map(|u| u.trim_end_matches('/').to_string());
        if let Some(v) = get("MIISIIJ_MAX_BLOB_BYTES") {
            c.max_blob_bytes = v.parse().with_context(|| "MIISIIJ_MAX_BLOB_BYTES is not a number")?;
            if c.max_blob_bytes == 0 {
                bail!("MIISIIJ_MAX_BLOB_BYTES must be positive");
            }
        }
        if let Some(v) = get("MIISIIJ_BLOB_QUOTA_BYTES") {
            c.blob_quota_bytes = v.parse().with_context(|| "MIISIIJ_BLOB_QUOTA_BYTES is not a number")?;
        }
        if let Some(v) = get("MIISIIJ_BLOB_QUOTA_PER_USER_BYTES") {
            c.blob_quota_per_user_bytes =
                v.parse().with_context(|| "MIISIIJ_BLOB_QUOTA_PER_USER_BYTES is not a number")?;
        }
        if let Some(v) = get("MIISIIJ_ARCHIVE_MAX_BYTES") {
            c.archive_max_bytes = v.parse().with_context(|| "MIISIIJ_ARCHIVE_MAX_BYTES is not a number")?;
        }
        if let Some(v) = get("MIISIIJ_OPEN_SIGNUP") {
            c.open_signup.enabled = parse_switch("MIISIIJ_OPEN_SIGNUP", &v)?;
        }
        if let Some(v) = get("MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS") {
            c.open_signup.max_accounts =
                v.parse().with_context(|| "MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS is not a number")?;
        }
        if let Some(v) = get("MIISIIJ_OPEN_SIGNUP_PER_IP_PER_DAY") {
            c.open_signup.per_ip_per_day =
                v.parse().with_context(|| "MIISIIJ_OPEN_SIGNUP_PER_IP_PER_DAY is not a number")?;
        }
        if let Some(v) = get("MIISIIJ_TRUSTED_PROXIES") {
            c.trusted_proxies = crate::client_addr::parse_ranges(&v).context("MIISIIJ_TRUSTED_PROXIES")?;
        }
        // Default: `shared` whenever open sign-up is on, `anyone` otherwise.
        c.user_lookup = match get("MIISIIJ_USER_LOOKUP").map(|v| v.trim().to_ascii_lowercase()) {
            None if c.open_signup.enabled => UserLookup::Shared,
            None => UserLookup::Anyone,
            Some(v) if v == "anyone" => UserLookup::Anyone,
            Some(v) if v == "shared" => UserLookup::Shared,
            Some(_) => bail!("MIISIIJ_USER_LOOKUP must be anyone or shared"),
        };
        let lk = (get("LIVEKIT_URL"), get("LIVEKIT_API_KEY"), get("LIVEKIT_API_SECRET"));
        c.livekit = match lk {
            (Some(url), Some(api_key), Some(api_secret)) => Some(LiveKitConfig { url, api_key, api_secret }),
            (None, None, None) => None,
            _ => bail!("LiveKit needs all of LIVEKIT_URL, LIVEKIT_API_KEY and LIVEKIT_API_SECRET"),
        };
        c.web_dir = get("MIISIIJ_WEB_DIR").map(PathBuf::from);
        c.admin_token = get("MIISIIJ_ADMIN_TOKEN");
        c.trust_proxy = get("MIISIIJ_TRUST_PROXY").as_deref() == Some("1");
        c.cors_origins = get("MIISIIJ_CORS_ORIGINS")
            .map(|v| v.split(',').map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect())
            .unwrap_or_default();
        let apns = (get("APNS_KEY_PATH"), get("APNS_KEY_ID"), get("APNS_TEAM_ID"));
        c.apns = match apns {
            (Some(key_path), Some(key_id), Some(team_id)) => Some(ApnsConfig {
                key_path: key_path.into(),
                key_id,
                team_id,
                default_bundle_id: get("APNS_BUNDLE_ID"),
            }),
            (None, None, None) => None,
            _ => bail!("APNs needs all of APNS_KEY_PATH, APNS_KEY_ID and APNS_TEAM_ID"),
        };
        Ok(c)
    }
}

/// Debug output never shows secrets.
impl fmt::Debug for Config {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Config")
            .field("data_dir", &self.data_dir)
            .field("listen", &self.listen)
            .field("public_url", &self.public_url)
            .field("max_blob_bytes", &self.max_blob_bytes)
            .field("blob_quota_bytes", &self.blob_quota_bytes)
            .field("livekit", &self.livekit.as_ref().map(|l| &l.url))
            .field("web_dir", &self.web_dir)
            .field("admin_token", &self.admin_token.as_ref().map(|_| "<set>"))
            .field("trust_proxy", &self.trust_proxy)
            .field("cors_origins", &self.cors_origins)
            .field("apns", &self.apns.as_ref().map(|a| &a.key_id))
            .field("rate_public", &self.rate_public)
            .field("rate_device", &self.rate_device)
            .field("open_signup", &self.open_signup)
            .field("blob_quota_per_user_bytes", &self.blob_quota_per_user_bytes)
            .field("trusted_proxies", &self.trusted_proxies)
            .field("user_lookup", &self.user_lookup)
            .field("archive_max_bytes", &self.archive_max_bytes)
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn cfg(vars: &[(&str, &str)]) -> anyhow::Result<Config> {
        let m: HashMap<String, String> = vars.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        Config::from_lookup(|k| m.get(k).cloned())
    }

    #[test]
    fn defaults() {
        let c = cfg(&[]).unwrap();
        assert_eq!(c.listen.to_string(), "127.0.0.1:7480");
        assert_eq!(c.max_blob_bytes, 104_857_600);
        assert_eq!(c.data_dir, PathBuf::from("./data"));
        assert!(c.livekit.is_none() && c.apns.is_none() && !c.trust_proxy);
    }

    #[test]
    fn partial_livekit_is_an_error() {
        assert!(cfg(&[("LIVEKIT_URL", "wss://x")]).is_err());
        let c = cfg(&[("LIVEKIT_URL", "wss://x"), ("LIVEKIT_API_KEY", "k"), ("LIVEKIT_API_SECRET", "s")]).unwrap();
        assert!(c.livekit.is_some());
    }

    #[test]
    fn debug_hides_secrets() {
        let c = cfg(&[
            ("MIISIIJ_ADMIN_TOKEN", "supersecretadmin"),
            ("LIVEKIT_URL", "wss://x"),
            ("LIVEKIT_API_KEY", "k"),
            ("LIVEKIT_API_SECRET", "supersecretlk"),
        ])
        .unwrap();
        let d = format!("{c:?}");
        assert!(!d.contains("supersecret"));
    }

    #[test]
    fn open_signup_is_off_by_default_and_capped() {
        let c = cfg(&[]).unwrap();
        assert_eq!(c.open_signup, OpenSignup { enabled: false, max_accounts: 300, per_ip_per_day: 5 });
        assert_eq!(c.blob_quota_per_user_bytes, 300 * 1024 * 1024);
        let c = cfg(&[
            ("MIISIIJ_OPEN_SIGNUP", "1"),
            ("MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS", "50"),
            ("MIISIIJ_OPEN_SIGNUP_PER_IP_PER_DAY", "2"),
            ("MIISIIJ_BLOB_QUOTA_PER_USER_BYTES", "0"),
        ])
        .unwrap();
        assert_eq!(c.open_signup, OpenSignup { enabled: true, max_accounts: 50, per_ip_per_day: 2 });
        assert_eq!(c.blob_quota_per_user_bytes, 0);
        assert!(!cfg(&[("MIISIIJ_OPEN_SIGNUP", "off")]).unwrap().open_signup.enabled);
        assert!(cfg(&[("MIISIIJ_OPEN_SIGNUP", "maybe")]).is_err());
        assert!(cfg(&[("MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS", "-1")]).is_err());
    }

    #[test]
    fn user_lookup_follows_open_signup_unless_given() {
        assert_eq!(cfg(&[]).unwrap().user_lookup, UserLookup::Anyone);
        assert_eq!(cfg(&[("MIISIIJ_OPEN_SIGNUP", "1")]).unwrap().user_lookup, UserLookup::Shared);
        assert_eq!(cfg(&[("MIISIIJ_OPEN_SIGNUP", "1"), ("MIISIIJ_USER_LOOKUP", "anyone")]).unwrap().user_lookup, UserLookup::Anyone);
        assert_eq!(cfg(&[("MIISIIJ_USER_LOOKUP", "Shared")]).unwrap().user_lookup, UserLookup::Shared);
        assert!(cfg(&[("MIISIIJ_USER_LOOKUP", "friends")]).is_err());
    }

    #[test]
    fn archive_cap_defaults_to_64_mib_and_zero_turns_it_off() {
        assert_eq!(cfg(&[]).unwrap().archive_max_bytes, 64 * 1024 * 1024);
        assert_eq!(cfg(&[("MIISIIJ_ARCHIVE_MAX_BYTES", "1000")]).unwrap().archive_max_bytes, 1000);
        assert_eq!(cfg(&[("MIISIIJ_ARCHIVE_MAX_BYTES", "0")]).unwrap().archive_max_bytes, 0);
        assert!(cfg(&[("MIISIIJ_ARCHIVE_MAX_BYTES", "lots")]).is_err());
    }

    #[test]
    fn trusted_proxies_list() {
        let c = cfg(&[("MIISIIJ_TRUSTED_PROXIES", "100.64.0.0/10 192.0.2.0/24,2001:db8::/32")]).unwrap();
        assert_eq!(c.trusted_proxies.len(), 3);
        assert!(cfg(&[("MIISIIJ_TRUSTED_PROXIES", "100.64.0.0/40")]).is_err());
        assert!(cfg(&[]).unwrap().trusted_proxies.is_empty());
    }

    #[test]
    fn cors_list() {
        let c = cfg(&[("MIISIIJ_CORS_ORIGINS", "http://localhost:1420, tauri://localhost")]).unwrap();
        assert_eq!(c.cors_origins, vec!["http://localhost:1420", "tauri://localhost"]);
    }
}
