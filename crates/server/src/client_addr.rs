//! Who is calling: the client address behind our own proxies.
//!
//! A request may pass a hosting platform's router (TLS, outside the
//! container), then Caddy inside the container, then this server on
//! 127.0.0.1. On a plain server Caddy itself is the first hop. With
//! `MIISIIJ_TRUST_PROXY=1` the chain is every `X-Forwarded-For` entry in
//! order, followed by the TCP peer. Proxies append on the right, so the rule
//! is:
//!
//! **Walk the chain from the right and take the first address that is not
//! one of our own proxies.** Our own proxies are loopback, private and
//! link-local addresses, plus any ranges in `MIISIIJ_TRUSTED_PROXIES`.
//!
//! Anything a client writes into `X-Forwarded-For` ends up to the left of the
//! address the router appends for it, so it can never move the result. If
//! an entry cannot be read before a usable address is found, or every entry
//! is one of ours, the address is unknown (`None`), and callers that must
//! not skip a limit refuse.

use anyhow::{bail, Context};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

/// An address range such as `10.0.0.0/8` or `fd00::/8`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cidr {
    net: IpAddr,
    prefix: u8,
}

impl Cidr {
    pub fn parse(s: &str) -> anyhow::Result<Cidr> {
        let (addr, prefix) = match s.split_once('/') {
            Some((a, p)) => (a, Some(p)),
            None => (s, None),
        };
        let net: IpAddr = addr.trim().parse().with_context(|| format!("{s} is not an address range"))?;
        let max = if net.is_ipv4() { 32 } else { 128 };
        let prefix = match prefix {
            Some(p) => p.trim().parse::<u8>().with_context(|| format!("{s} has a bad prefix length"))?,
            None => max,
        };
        if prefix > max {
            bail!("{s} has a prefix longer than the address");
        }
        Ok(Cidr { net, prefix })
    }

    pub fn contains(&self, ip: IpAddr) -> bool {
        match (self.net, normalize(ip)) {
            (IpAddr::V4(n), IpAddr::V4(a)) => mask_eq(&n.octets(), &a.octets(), self.prefix),
            (IpAddr::V6(n), IpAddr::V6(a)) => mask_eq(&n.octets(), &a.octets(), self.prefix),
            _ => false,
        }
    }
}

impl std::fmt::Display for Cidr {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}/{}", self.net, self.prefix)
    }
}

fn mask_eq(a: &[u8], b: &[u8], prefix: u8) -> bool {
    let full = (prefix / 8) as usize;
    if a[..full] != b[..full] {
        return false;
    }
    let rest = prefix % 8;
    rest == 0 || (a[full] ^ b[full]) & (0xffu8 << (8 - rest)) == 0
}

/// The ranges that always count as our own proxies: loopback, private
/// (RFC 1918, IPv6 unique local) and link-local. This is a superset of
/// Caddy's `private_ranges`.
pub const BUILT_IN_PROXY_RANGES: [&str; 8] =
    ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"];

/// Parses `MIISIIJ_TRUSTED_PROXIES`: extra ranges, separated by spaces or
/// commas.
pub fn parse_ranges(s: &str) -> anyhow::Result<Vec<Cidr>> {
    s.split(|c: char| c == ',' || c.is_whitespace()).filter(|t| !t.is_empty()).map(Cidr::parse).collect()
}

/// An IPv4 address written as IPv6 (`::ffff:a.b.c.d`) is the IPv4 address.
pub fn normalize(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => IpAddr::V6(v6),
        },
        v4 => v4,
    }
}

/// Whether `ip` is one of our own proxies.
pub fn is_ours(ip: IpAddr, extra: &[Cidr]) -> bool {
    let ip = normalize(ip);
    let built_in = match ip {
        IpAddr::V4(v4) => v4.is_loopback() || v4.is_private() || v4.is_link_local() || v4 == Ipv4Addr::UNSPECIFIED,
        IpAddr::V6(v6) => {
            let first = v6.segments()[0];
            v6.is_loopback() || v6 == Ipv6Addr::UNSPECIFIED || (first & 0xfe00) == 0xfc00 || (first & 0xffc0) == 0xfe80
        }
    };
    built_in || extra.iter().any(|c| c.contains(ip))
}

/// One `X-Forwarded-For` entry: a bare address, or with a port
/// (`1.2.3.4:5`, `[2001:db8::1]:5`), or a bracketed IPv6 address.
fn parse_entry(s: &str) -> Option<IpAddr> {
    let s = s.trim().trim_matches('"');
    s.parse::<IpAddr>()
        .ok()
        .or_else(|| s.parse::<SocketAddr>().ok().map(|a| a.ip()))
        .or_else(|| s.strip_prefix('[').and_then(|r| r.strip_suffix(']')).and_then(|r| r.parse().ok()))
        .map(normalize)
}

/// The client address. `forwarded_for` holds every `X-Forwarded-For` header
/// value in the order received. Without `trust_proxy` it is the TCP peer.
pub fn derive(trust_proxy: bool, extra: &[Cidr], forwarded_for: &[&str], peer: Option<SocketAddr>) -> Option<IpAddr> {
    let peer = peer.map(|p| normalize(p.ip()));
    if !trust_proxy {
        return peer;
    }
    let entries = forwarded_for.iter().flat_map(|v| v.split(','));
    let chain: Vec<Option<IpAddr>> = entries.map(parse_entry).chain(peer.map(Some)).collect();
    for hop in chain.iter().rev() {
        match hop {
            None => return None,
            Some(ip) if is_ours(*ip, extra) => continue,
            Some(ip) => return Some(*ip),
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(s: &str) -> IpAddr {
        s.parse().unwrap()
    }

    fn peer(s: &str) -> Option<SocketAddr> {
        Some(SocketAddr::new(ip(s), 40000))
    }

    fn d(xff: &[&str], p: &str) -> Option<IpAddr> {
        derive(true, &[], xff, peer(p))
    }

    #[test]
    fn the_real_three_hop_shape() {
        // The router put the visitor in, Caddy appended the router, and
        // Caddy itself is the TCP peer.
        assert_eq!(d(&["203.0.113.5, 10.0.2.2"], "127.0.0.1"), Some(ip("203.0.113.5")));
        assert_eq!(d(&["203.0.113.5, 172.17.0.1"], "127.0.0.1"), Some(ip("203.0.113.5")));
        // What the old Caddyfile delivered: only the router. Unknown.
        assert_eq!(d(&["10.0.2.2"], "127.0.0.1"), None);
        assert_eq!(d(&["127.0.0.1"], "127.0.0.1"), None);
        assert_eq!(d(&[], "127.0.0.1"), None);
    }

    #[test]
    fn forged_entries_on_the_left_never_move_the_result() {
        for forged in ["6.6.6.6", "10.9.9.9", "127.0.0.1", "not-an-address", "unknown", "2001:db8::66", "1.2.3.4, 5.6.7.8"] {
            let xff = format!("{forged}, 203.0.113.5, 10.0.2.2");
            assert_eq!(d(&[&xff], "127.0.0.1"), Some(ip("203.0.113.5")), "{forged}");
            // A forged header line of its own comes first, so it is also left.
            assert_eq!(d(&[forged, "203.0.113.5, 10.0.2.2"], "127.0.0.1"), Some(ip("203.0.113.5")), "{forged}");
        }
        // But never the left-most when the right-most public one is real.
        assert_eq!(d(&["198.51.100.1, 203.0.113.5, 10.0.2.2"], "127.0.0.1"), Some(ip("203.0.113.5")));
    }

    #[test]
    fn an_unreadable_hop_before_any_usable_one_means_unknown() {
        assert_eq!(d(&["203.0.113.5, garbage, 10.0.2.2"], "127.0.0.1"), None);
        assert_eq!(d(&["203.0.113.5, "], "127.0.0.1"), None);
    }

    #[test]
    fn ipv6_ports_and_mapped_addresses() {
        assert_eq!(d(&["2001:db8:1::7, fd00::2"], "::1"), Some(ip("2001:db8:1::7")));
        assert_eq!(d(&["[2001:db8:1::7]:443, fe80::1"], "127.0.0.1"), Some(ip("2001:db8:1::7")));
        assert_eq!(d(&["203.0.113.5:51234, 10.0.2.2"], "127.0.0.1"), Some(ip("203.0.113.5")));
        assert_eq!(d(&["::ffff:203.0.113.5, ::ffff:10.0.2.2"], "::ffff:127.0.0.1"), Some(ip("203.0.113.5")));
    }

    #[test]
    fn extra_ranges_and_untrusting_modes() {
        // A router in shared address space is ours only when configured.
        let extra = parse_ranges("100.64.0.0/10, 192.0.2.0/24").unwrap();
        assert_eq!(derive(true, &[], &["203.0.113.5, 100.64.3.4"], peer("127.0.0.1")), Some(ip("100.64.3.4")));
        assert_eq!(derive(true, &extra, &["203.0.113.5, 100.64.3.4"], peer("127.0.0.1")), Some(ip("203.0.113.5")));
        // A public peer is itself the client, whatever the header says.
        assert_eq!(d(&["203.0.113.5"], "198.51.100.9"), Some(ip("198.51.100.9")));
        // Without trust_proxy the header is ignored.
        assert_eq!(derive(false, &[], &["203.0.113.5"], peer("127.0.0.1")), Some(ip("127.0.0.1")));
        assert_eq!(derive(true, &[], &["203.0.113.5"], None), Some(ip("203.0.113.5")));
    }

    #[test]
    fn ranges_parse_and_match() {
        let c = Cidr::parse("172.16.0.0/12").unwrap();
        assert!(c.contains(ip("172.31.255.255")) && !c.contains(ip("172.32.0.0")));
        let c = Cidr::parse("2001:db8::/32").unwrap();
        assert!(c.contains(ip("2001:db8:ffff::1")) && !c.contains(ip("2001:db9::1")));
        assert!(Cidr::parse("10.0.0.1").unwrap().contains(ip("10.0.0.1")));
        assert!(Cidr::parse("10.0.0.0/33").is_err() && Cidr::parse("nope/8").is_err());
        for r in BUILT_IN_PROXY_RANGES {
            let c = Cidr::parse(r).unwrap();
            // Every built-in range is recognised by is_ours.
            assert!(is_ours(c.net, &[]), "{r}");
        }
        assert!(!is_ours(ip("100.64.0.1"), &[]) && !is_ours(ip("8.8.8.8"), &[]) && !is_ours(ip("2001:db8::1"), &[]));
    }
}
