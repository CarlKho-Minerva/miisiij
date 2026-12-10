//! Accounts without an invitation ("open sign-up").
//!
//! The door is off unless the owner turns it on, stops at an account cap,
//! and allows a few new accounts per client address per day. The daily
//! counter never stores an address: each row is keyed by an HMAC of the
//! address and the day under a server-side key kept in the data directory
//! (`signup-address.key`, created on first start, never printed). Rows older
//! than two days are deleted by housekeeping.
//!
//! IPv6 addresses are counted per /64 network, because one household or
//! phone usually holds a whole /64 and could otherwise pick a fresh address
//! for every attempt. IPv4-mapped IPv6 addresses count as the IPv4 address.

use anyhow::{bail, Context};
use hmac::{Hmac, Mac};
use sha2::Sha256;
use std::io::Write;
use std::net::IpAddr;
use std::path::Path;

pub const KEY_FILE: &str = "signup-address.key";
pub const DAY_SECS: u64 = 86400;
const LABEL: &[u8] = b"miisiij/signup-address/v1";

/// The day number (UTC) of a unix time.
pub fn day_of(now_secs: u64) -> u64 {
    now_secs / DAY_SECS
}

/// Seconds until the next UTC day starts, at least 1.
pub fn secs_until_tomorrow(now_secs: u64) -> u64 {
    (DAY_SECS - now_secs % DAY_SECS).max(1)
}

/// The part of an address that is counted: all of IPv4, the /64 of IPv6.
pub fn counted_bytes(ip: IpAddr) -> Vec<u8> {
    match ip {
        IpAddr::V4(v4) => v4.octets().to_vec(),
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => v4.octets().to_vec(),
            None => v6.octets()[..8].to_vec(),
        },
    }
}

/// The secret that keys the address hashes. Not `Debug`, never logged.
pub struct AddressKey([u8; 32]);

impl AddressKey {
    #[cfg(test)]
    pub fn from_bytes(b: [u8; 32]) -> Self {
        AddressKey(b)
    }

    /// Reads `<data_dir>/signup-address.key`, creating it (mode 600) on
    /// first start. A damaged file stops the server rather than being
    /// replaced silently; deleting it is safe and only resets the counters.
    pub fn load_or_create(data_dir: &Path) -> anyhow::Result<Self> {
        let path = data_dir.join(KEY_FILE);
        match std::fs::read_to_string(&path) {
            Ok(text) => {
                let raw = hex::decode(text.trim()).ok().filter(|b| b.len() == 32);
                let Some(raw) = raw else {
                    bail!("{} is damaged; delete it and restart to make a new one (this only resets the daily sign-up counters)", path.display())
                };
                let mut k = [0u8; 32];
                k.copy_from_slice(&raw);
                Ok(AddressKey(k))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let key = crate::routes::random_bytes::<32>();
                let tmp = data_dir.join(format!("{KEY_FILE}.tmp"));
                let mut opts = std::fs::OpenOptions::new();
                opts.write(true).create(true).truncate(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    opts.mode(0o600);
                }
                let mut f = opts.open(&tmp).with_context(|| format!("creating {}", tmp.display()))?;
                f.write_all(hex::encode(key).as_bytes())?;
                f.sync_all()?;
                drop(f);
                std::fs::rename(&tmp, &path).with_context(|| format!("creating {}", path.display()))?;
                Ok(AddressKey(key))
            }
            Err(e) => Err(e).with_context(|| format!("reading {}", path.display())),
        }
    }

    /// The counter key for this address on this day. A different day gives
    /// an unrelated value, so rows cannot be linked across days without the
    /// key.
    pub fn hash(&self, day: u64, ip: IpAddr) -> Vec<u8> {
        let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(&self.0).expect("HMAC takes any key length");
        mac.update(LABEL);
        mac.update(&day.to_be_bytes());
        mac.update(&counted_bytes(ip));
        mac.finalize().into_bytes()[..16].to_vec()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ipv6_counts_per_64_and_mapped_v4_as_v4() {
        let a: IpAddr = "2001:db8:1:2:aaaa::1".parse().unwrap();
        let b: IpAddr = "2001:db8:1:2:bbbb::9".parse().unwrap();
        let c: IpAddr = "2001:db8:1:3::1".parse().unwrap();
        assert_eq!(counted_bytes(a), counted_bytes(b));
        assert_ne!(counted_bytes(a), counted_bytes(c));
        let v4: IpAddr = "203.0.113.7".parse().unwrap();
        let mapped: IpAddr = "::ffff:203.0.113.7".parse().unwrap();
        assert_eq!(counted_bytes(v4), counted_bytes(mapped));
    }

    #[test]
    fn hashes_differ_by_day_and_key_and_hold_no_address() {
        let ip: IpAddr = "203.0.113.7".parse().unwrap();
        let k = AddressKey::from_bytes([7; 32]);
        assert_eq!(k.hash(1, ip), k.hash(1, ip));
        assert_ne!(k.hash(1, ip), k.hash(2, ip));
        assert_ne!(k.hash(1, ip), AddressKey::from_bytes([8; 32]).hash(1, ip));
        assert!(!k.hash(1, ip).windows(4).any(|w| w == [203, 0, 113, 7]));
    }

    #[test]
    fn key_file_is_created_once_private_and_damage_is_loud() {
        let dir = tempfile::tempdir().unwrap();
        let ip: IpAddr = "198.51.100.1".parse().unwrap();
        let a = AddressKey::load_or_create(dir.path()).unwrap();
        let b = AddressKey::load_or_create(dir.path()).unwrap();
        assert_eq!(a.hash(5, ip), b.hash(5, ip));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(KEY_FILE)).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        std::fs::write(dir.path().join(KEY_FILE), "short").unwrap();
        assert!(AddressKey::load_or_create(dir.path()).is_err());
        assert_eq!(secs_until_tomorrow(86400 * 3), 86400);
        assert_eq!(secs_until_tomorrow(86400 * 3 + 86399), 1);
    }
}
