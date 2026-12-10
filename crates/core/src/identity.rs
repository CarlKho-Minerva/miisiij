//! Account identity: the account identity key (AIK), device certificates,
//! revocations, safety numbers and the recovery kit. Signatures are plain
//! Ed25519 (ed25519-dalek); nothing here is a new construction.

use crate::error::{Error, Result};
use crate::util::{hkdf32, random_bytes, random_hex};
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305};
use ed25519_dalek::{Signer, SigningKey};
use miisiij_proto::identity::{base32_lower, user_id_from_aik};
use miisiij_proto::{labels, DeviceCert, Revocation};
use sha2::{Digest, Sha512};
use zeroize::Zeroize;

pub struct Aik {
    secret: [u8; 32],
}

impl Drop for Aik {
    fn drop(&mut self) {
        self.secret.zeroize();
    }
}

impl Aik {
    pub fn generate() -> Result<Self> {
        Ok(Aik { secret: random_bytes::<32>()? })
    }
    pub fn from_secret(secret: &[u8]) -> Result<Self> {
        Ok(Aik { secret: secret.try_into().map_err(|_| Error::Crypto("identity key must be 32 bytes".into()))? })
    }
    pub fn secret(&self) -> &[u8; 32] {
        &self.secret
    }
    pub fn public(&self) -> [u8; 32] {
        SigningKey::from_bytes(&self.secret).verifying_key().to_bytes()
    }
    pub fn user_id(&self) -> String {
        user_id_from_aik(&self.public())
    }
    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        SigningKey::from_bytes(&self.secret).sign(message).to_bytes().to_vec()
    }
    pub fn certify(&self, device_id: &str, sig_pub: &[u8], now_s: u64) -> DeviceCert {
        let mut cert = DeviceCert {
            user_id: self.user_id(),
            device_id: device_id.to_string(),
            aik_pub: self.public().to_vec(),
            sig_pub: sig_pub.to_vec(),
            created_at: now_s,
            aik_sig: Vec::new(),
        };
        cert.aik_sig = self.sign(&cert.signing_input());
        cert
    }
    pub fn revoke(&self, device_id: &str, now_s: u64) -> Revocation {
        let mut rev = Revocation { user_id: self.user_id(), device_id: device_id.to_string(), revoked_at: now_s, aik_sig: Vec::new() };
        rev.aik_sig = self.sign(&rev.signing_input());
        rev
    }
}

pub fn new_device_id() -> Result<String> {
    Ok(format!("d{}", random_hex(16)?))
}

/// Thirty decimal digits for one identity, in the manner of Signal's numeric
/// fingerprint: an iterated SHA-512 over the identity key and user id.
fn fingerprint(user_id: &str, aik_pub: &[u8]) -> String {
    let mut h = Sha512::new();
    h.update(miisiij_proto::signing_input(labels::SAFETY_NUMBER, &[aik_pub, user_id.as_bytes()]));
    let mut digest = h.finalize();
    for _ in 0..5200 {
        let mut h = Sha512::new();
        h.update(digest);
        h.update(aik_pub);
        digest = h.finalize();
    }
    let mut out = String::with_capacity(30);
    for chunk in digest[..30].chunks(5) {
        let n = chunk.iter().fold(0u64, |acc, b| (acc << 8) | *b as u64) % 100_000;
        out.push_str(&format!("{n:05}"));
    }
    out
}

/// The 60-digit safety number two people compare. It is the same on both
/// sides and changes if either identity key changes.
pub fn safety_number(a_user: &str, a_aik: &[u8], b_user: &str, b_aik: &[u8]) -> String {
    let fa = fingerprint(a_user, a_aik);
    let fb = fingerprint(b_user, b_aik);
    let joined = if fa <= fb { format!("{fa}{fb}") } else { format!("{fb}{fa}") };
    joined.as_bytes().chunks(5).map(|c| std::str::from_utf8(c).unwrap()).collect::<Vec<_>>().join(" ")
}

// ---- recovery kit ----------------------------------------------------------

const KIT_PREFIX: &str = "miisiij-recovery-1";

/// Returns `(kit, blob)`. The kit is what the person keeps; the blob goes to
/// the server and is useless without the kit.
pub fn make_recovery(aik: &Aik, payload_json: &[u8]) -> Result<(String, Vec<u8>)> {
    let key = random_bytes::<32>()?;
    let user_id = aik.user_id();
    let kit = format!("{KIT_PREFIX}.{user_id}.{}", base32_lower(&key));
    Ok((kit, seal_recovery(&key, &user_id, payload_json)?))
}

fn seal_recovery(key: &[u8; 32], user_id: &str, plain: &[u8]) -> Result<Vec<u8>> {
    let k = hkdf32(key, labels::BACKUP);
    let nonce = random_bytes::<24>()?;
    let cipher = XChaCha20Poly1305::new((&k).into());
    let sealed = cipher.encrypt((&nonce).into(), Payload { msg: plain, aad: user_id.as_bytes() }).map_err(Error::crypto)?;
    let mut out = nonce.to_vec();
    out.extend_from_slice(&sealed);
    Ok(out)
}

/// Splits a kit into `(user_id, key)`.
pub fn parse_kit(kit: &str) -> Result<(String, [u8; 32])> {
    let bad = || Error::Input("that is not a Miisiij recovery kit".into());
    let mut parts = kit.trim().split('.');
    if parts.next() != Some(KIT_PREFIX) {
        return Err(bad());
    }
    let user_id = parts.next().ok_or_else(bad)?.to_string();
    let key = base32_decode(parts.next().ok_or_else(bad)?).ok_or_else(bad)?;
    Ok((user_id, key.try_into().map_err(|_| bad())?))
}

pub fn open_recovery(key: &[u8; 32], user_id: &str, blob: &[u8]) -> Result<Vec<u8>> {
    if blob.len() < 24 + 16 {
        return Err(Error::Crypto("recovery data is too short".into()));
    }
    let k = hkdf32(key, labels::BACKUP);
    let cipher = XChaCha20Poly1305::new((&k).into());
    cipher
        .decrypt((&blob[..24]).into(), Payload { msg: &blob[24..], aad: user_id.as_bytes() })
        .map_err(|_| Error::Crypto("the recovery kit does not open this account".into()))
}

fn base32_decode(s: &str) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let (mut buffer, mut bits) = (0u32, 0u32);
    for c in s.bytes() {
        let v = match c {
            b'a'..=b'z' => c - b'a',
            b'2'..=b'7' => c - b'2' + 26,
            _ => return None,
        } as u32;
        buffer = (buffer << 5) | v;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
        }
    }
    // The unused low bits of the last character must be zero, so that one
    // key has exactly one spelling.
    if bits > 0 && buffer & ((1 << bits) - 1) != 0 {
        return None;
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use miisiij_proto::identity::{verify_cert, verify_revocation};

    #[test]
    fn cert_and_revocation_verify_and_reject_tampering() {
        let aik = Aik::generate().unwrap();
        let device = new_device_id().unwrap();
        let cert = aik.certify(&device, &[5u8; 32], 1000);
        assert!(verify_cert(&cert));
        let mut wrong_user = cert.clone();
        wrong_user.user_id = Aik::generate().unwrap().user_id();
        assert!(!verify_cert(&wrong_user));
        let mut wrong_key = cert.clone();
        wrong_key.sig_pub = vec![6u8; 32];
        assert!(!verify_cert(&wrong_key));
        // A different identity key cannot claim the same user id.
        let other = Aik::generate().unwrap();
        let mut swapped = other.certify(&device, &[5u8; 32], 1000);
        swapped.user_id = cert.user_id.clone();
        assert!(!verify_cert(&swapped));

        let rev = aik.revoke(&device, 2000);
        assert!(verify_revocation(&rev, &aik.public()));
        assert!(!verify_revocation(&rev, &other.public()));
    }

    #[test]
    fn safety_number_is_symmetric_and_identity_bound() {
        let a = Aik::generate().unwrap();
        let b = Aik::generate().unwrap();
        let c = Aik::generate().unwrap();
        let ab = safety_number(&a.user_id(), &a.public(), &b.user_id(), &b.public());
        let ba = safety_number(&b.user_id(), &b.public(), &a.user_id(), &a.public());
        assert_eq!(ab, ba);
        assert_eq!(ab.replace(' ', "").len(), 60);
        assert_ne!(ab, safety_number(&a.user_id(), &a.public(), &c.user_id(), &c.public()));
    }

    #[test]
    fn recovery_round_trip() {
        let aik = Aik::generate().unwrap();
        let (kit, blob) = make_recovery(&aik, b"{\"x\":1}").unwrap();
        let (user_id, key) = parse_kit(&kit).unwrap();
        assert_eq!(user_id, aik.user_id());
        assert_eq!(open_recovery(&key, &user_id, &blob).unwrap(), b"{\"x\":1}");
        let mut bad = key;
        bad[3] ^= 1;
        assert!(open_recovery(&bad, &user_id, &blob).is_err());
        assert!(open_recovery(&key, "uother", &blob).is_err());
        assert!(parse_kit("hello").is_err());
        // A kit with stray bits in its last character is refused, not
        // quietly read as the same key.
        let last = kit.chars().last().unwrap();
        let stray = if last == 'a' { 'b' } else { 'r' };
        let mut odd = kit.clone();
        odd.pop();
        odd.push(stray);
        assert!(parse_kit(&odd).is_err());
    }
}
