//! Attachment encryption.
//!
//! XChaCha20-Poly1305 in the STREAM construction (Hoang, Reyhanitabar,
//! Rogaway, Vizár 2015) as implemented by the RustCrypto `aead` crate: the
//! file is cut into 64 KiB segments, each sealed under the same random key
//! with a counter nonce, and the last segment is flagged so truncation is
//! detected. Layout: 19-byte random nonce prefix, then the sealed segments.

use crate::error::{Error, Result};
use crate::util::random_bytes;
use chacha20poly1305::aead::stream::{DecryptorBE32, EncryptorBE32};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305};

const SEGMENT: usize = 64 * 1024;
const TAG: usize = 16;
const PREFIX: usize = 19;

/// Encrypts `plain` under a fresh random key. Returns `(key, ciphertext)`.
pub fn seal(plain: &[u8]) -> Result<([u8; 32], Vec<u8>)> {
    let key = random_bytes::<32>()?;
    Ok((key, seal_with_key(&key, plain)?))
}

pub fn seal_with_key(key: &[u8; 32], plain: &[u8]) -> Result<Vec<u8>> {
    let prefix = random_bytes::<PREFIX>()?;
    let cipher = XChaCha20Poly1305::new(key.into());
    let mut enc = EncryptorBE32::from_aead(cipher, prefix.as_slice().into());
    let mut out = Vec::with_capacity(PREFIX + plain.len() + (plain.len() / SEGMENT + 1) * TAG);
    out.extend_from_slice(&prefix);
    let mut chunks = plain.chunks(SEGMENT).peekable();
    if chunks.peek().is_none() {
        let sealed = enc.encrypt_last(&[][..]).map_err(Error::crypto)?;
        out.extend_from_slice(&sealed);
        return Ok(out);
    }
    while let Some(chunk) = chunks.next() {
        if chunks.peek().is_some() {
            out.extend_from_slice(&enc.encrypt_next(chunk).map_err(Error::crypto)?);
        } else {
            out.extend_from_slice(&enc.encrypt_last(chunk).map_err(Error::crypto)?);
            break;
        }
    }
    Ok(out)
}

/// Decrypts and authenticates a blob made by [`seal`]. Fails closed on any
/// modification, reordering or truncation.
pub fn open(key: &[u8], sealed: &[u8]) -> Result<Vec<u8>> {
    let key: &[u8; 32] = key.try_into().map_err(|_| Error::Crypto("attachment key must be 32 bytes".into()))?;
    if sealed.len() < PREFIX + TAG {
        return Err(Error::Crypto("attachment is too short".into()));
    }
    let (prefix, body) = sealed.split_at(PREFIX);
    let cipher = XChaCha20Poly1305::new(key.into());
    let mut dec = DecryptorBE32::from_aead(cipher, prefix.into());
    let mut out = Vec::with_capacity(body.len());
    let mut chunks = body.chunks(SEGMENT + TAG).peekable();
    while let Some(chunk) = chunks.next() {
        if chunks.peek().is_some() {
            out.extend_from_slice(&dec.decrypt_next(chunk).map_err(|_| Error::Crypto("attachment failed authentication".into()))?);
        } else {
            out.extend_from_slice(&dec.decrypt_last(chunk).map_err(|_| Error::Crypto("attachment failed authentication".into()))?);
            break;
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_sizes() {
        for size in [0usize, 1, 100, SEGMENT - 1, SEGMENT, SEGMENT + 1, 3 * SEGMENT, 3 * SEGMENT + 7] {
            let plain: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
            let (key, sealed) = seal(&plain).unwrap();
            assert_eq!(open(&key, &sealed).unwrap(), plain, "size {size}");
        }
    }

    #[test]
    fn tamper_truncate_and_wrong_key_fail() {
        let plain = vec![7u8; 2 * SEGMENT + 10];
        let (key, sealed) = seal(&plain).unwrap();
        let mut flipped = sealed.clone();
        flipped[PREFIX + 5] ^= 1;
        assert!(open(&key, &flipped).is_err());
        assert!(open(&key, &sealed[..sealed.len() - 1]).is_err());
        // Dropping the whole last segment must fail too (truncation).
        assert!(open(&key, &sealed[..PREFIX + SEGMENT + TAG]).is_err());
        let mut other = key;
        other[0] ^= 1;
        assert!(open(&other, &sealed).is_err());
        // Swapping two segments must fail (reordering).
        let mut swapped = sealed.clone();
        let (a, b) = (PREFIX, PREFIX + SEGMENT + TAG);
        let first: Vec<u8> = swapped[a..b].to_vec();
        let second: Vec<u8> = swapped[b..b + SEGMENT + TAG].to_vec();
        swapped[a..b].copy_from_slice(&second);
        swapped[b..b + SEGMENT + TAG].copy_from_slice(&first);
        assert!(open(&key, &swapped).is_err());
    }
}
