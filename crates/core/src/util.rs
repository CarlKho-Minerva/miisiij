use crate::error::{Error, Result};
use sha2::{Digest, Sha256};

pub fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let mut out = [0u8; N];
    getrandom::getrandom(&mut out).map_err(|e| Error::Crypto(format!("no randomness: {e}")))?;
    Ok(out)
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut out = vec![0u8; bytes];
    getrandom::getrandom(&mut out).map_err(|e| Error::Crypto(format!("no randomness: {e}")))?;
    Ok(hex::encode(out))
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    Sha256::digest(data).into()
}

/// HKDF-SHA256 with a domain-separation label.
pub fn hkdf32(key: &[u8], label: &[u8]) -> [u8; 32] {
    let hk = hkdf::Hkdf::<Sha256>::new(None, key);
    let mut out = [0u8; 32];
    hk.expand(label, &mut out).expect("32 bytes is a valid HKDF-SHA256 output length");
    out
}

/// FNV-1a, used only to notice which stored values changed.
pub fn fnv64(data: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in data {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}
