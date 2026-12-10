//! The opt-in message archive: one encrypted snapshot of a person's message
//! history, kept on their own server so a device restored with the recovery
//! kit can get earlier messages back.
//!
//! Key. HKDF-SHA-256 of the account identity key's secret with the label
//! `miisiij/archive-key/v1`. Every device of the account holds that secret,
//! and a device restored with the recovery kit gets it from the recovery
//! record, so all of them derive the same key. The server never sees it.
//!
//! Layout. The plaintext is a 28-byte header, then the body, then zero
//! bytes up to the padded size:
//!
//! ```text
//! magic "MSJARCHV" (8) | major (1) | minor (1) | compression (1) | 0 (1)
//! | made_at, unix ms, u64 big-endian (8) | body length, u64 big-endian (8)
//! | body | zero padding
//! ```
//!
//! The body is the JSON of [`ArchiveDoc`], compressed with raw DEFLATE when
//! `compression` is 1. The padded plaintext is sealed with the attachment
//! construction (`blob::seal_with_key`: XChaCha20-Poly1305 in STREAM, 64 KiB
//! segments, a fresh random 19-byte nonce prefix every time), so any change,
//! reordering or truncation fails to open, and nothing is read before the
//! whole file has been authenticated.
//!
//! Padding. The plaintext is padded to the next power of two, at least
//! 64 KiB, and at most what still fits the server's cap once sealed, so the
//! stored size says little more than a rough order of magnitude.
//!
//! What it holds: conversations (id, kind, title, members), the names of
//! the people in them as known on the device, and text messages with their
//! edits, reactions, delivery state and attachment descriptors (with
//! thumbnails). What it never holds: MLS group state, any private key, the
//! device token, attachment contents, messages set to disappear, messages
//! deleted for everyone, and messages not yet sent.

use crate::blob;
use crate::content::ConvKind;
use crate::error::{Error, Result};
use crate::model::{Message, MsgKind, MsgState};
use crate::util::{hkdf32, sha256};
use miisiij_proto::labels;
use serde::{Deserialize, Serialize};
use std::io::{Read, Write};

pub const FORMAT_MAJOR: u8 = 1;
pub const FORMAT_MINOR: u8 = 0;
const MAGIC: &[u8; 8] = b"MSJARCHV";
const HEADER: usize = 28;
const COMPRESSION_NONE: u8 = 0;
const COMPRESSION_DEFLATE: u8 = 1;
/// The smallest padded size.
pub const MIN_BUCKET: u64 = 64 * 1024;
/// What a decompressed body may grow to, so a damaged or hostile archive
/// cannot exhaust memory. An honest one is far smaller.
const MAX_INFLATED: u64 = 1 << 30;
/// `blob::seal_with_key`'s overhead: nonce prefix, then a tag per segment.
const PREFIX: u64 = 19;
const SEGMENT: u64 = 64 * 1024;
const TAG: u64 = 16;
/// `archive.due` turns true this long after the last success.
pub const DUE_AFTER_MS: u64 = 20 * 3600 * 1000;

/// What a host shows when the person turns backups on.
pub const NOTICE: &str = "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too.";

/// Error codes of the archive methods. Each comes with a plain sentence.
pub mod codes {
    /// `archive.backup_now` while backups are off on this device.
    pub const OFF: &str = "archive_off";
    /// The server keeps no archives (an older server, or its owner set the cap to 0).
    pub const UNAVAILABLE: &str = "archive_unavailable";
    /// `archive.set_enabled {on: true}` before the account has a recovery kit.
    pub const NEEDS_KIT: &str = "archive_needs_kit";
    /// The history is larger than the server's cap even after compression.
    pub const TOO_LARGE: &str = "archive_too_large";
    /// The archive was written by a newer version of the format.
    pub const NEWER: &str = "archive_newer";
}

pub const NEEDS_KIT_SENTENCE: &str = "Make a recovery kit first, so a new phone can open your backup.";
pub const OFF_SENTENCE: &str = "Backups are turned off on this device.";
pub const UNAVAILABLE_SENTENCE: &str = "This server does not keep message backups. Ask the person who runs it to turn them on.";
pub const NEWER_SENTENCE: &str = "This backup was made by a newer version of Miisiij. Update the app, then restore again.";
pub const UNOPENABLE_SENTENCE: &str = "The backup could not be opened. It may be damaged, or it belongs to another account. Nothing was imported.";

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ArchiveConv {
    pub id: String,
    pub kind: ConvKind,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub members: Vec<String>,
    #[serde(default)]
    pub created_at: u64,
    #[serde(default)]
    pub last_ts: u64,
    /// The person had already left it when the archive was made.
    #[serde(default)]
    pub left: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ArchiveContact {
    pub user_id: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub display_name: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ArchiveDoc {
    /// The format's major version, repeated inside the body.
    pub v: u8,
    pub user_id: String,
    #[serde(default)]
    pub convs: Vec<ArchiveConv>,
    #[serde(default)]
    pub contacts: Vec<ArchiveContact>,
    #[serde(default)]
    pub messages: Vec<Message>,
}

/// The archive key of an account.
pub fn key_for(aik_secret: &[u8]) -> [u8; 32] {
    hkdf32(aik_secret, labels::ARCHIVE)
}

/// Whether a message belongs in an archive.
pub fn keep(m: &Message) -> bool {
    m.kind == MsgKind::Text && !m.deleted && m.expire_secs == 0 && m.expires_at.is_none() && m.state != MsgState::Sending
}

/// An archive before padding and encryption.
pub struct Encoded {
    /// Header and compressed body.
    pub bytes: Vec<u8>,
    /// SHA-256 of the uncompressed body: identical when nothing changed.
    pub digest: [u8; 32],
}

/// Serialises and compresses. `made_at` goes in the header, not the body,
/// so the digest only changes when the content does.
pub fn encode(doc: &ArchiveDoc, made_at: u64) -> Result<Encoded> {
    let json = serde_json::to_vec(doc).map_err(Error::crypto)?;
    let digest = sha256(&json);
    let mut enc = flate2::write::DeflateEncoder::new(Vec::with_capacity(json.len() / 4 + 64), flate2::Compression::default());
    enc.write_all(&json).map_err(Error::crypto)?;
    let body = enc.finish().map_err(Error::crypto)?;
    let mut bytes = Vec::with_capacity(HEADER + body.len());
    bytes.extend_from_slice(MAGIC);
    bytes.extend_from_slice(&[FORMAT_MAJOR, FORMAT_MINOR, COMPRESSION_DEFLATE, 0]);
    bytes.extend_from_slice(&made_at.to_be_bytes());
    bytes.extend_from_slice(&(body.len() as u64).to_be_bytes());
    bytes.extend_from_slice(&body);
    Ok(Encoded { bytes, digest })
}

/// The sealed size of a plaintext of `p` bytes.
pub fn sealed_len(p: u64) -> u64 {
    PREFIX + p + TAG * p.div_ceil(SEGMENT).max(1)
}

/// The largest plaintext whose sealed size fits `max_sealed`.
pub fn max_plain(max_sealed: u64) -> u64 {
    if max_sealed <= PREFIX + TAG {
        return 0;
    }
    let segments = (max_sealed - PREFIX).div_ceil(SEGMENT + TAG);
    let p = max_sealed - PREFIX - TAG * segments;
    // One segment fewer can leave room for a few more bytes; never more.
    debug_assert!(sealed_len(p) <= max_sealed);
    p
}

/// The padded plaintext size for `n` bytes under a sealed cap.
pub fn padded_len(n: u64, max_sealed: u64) -> Result<u64> {
    let limit = max_plain(max_sealed);
    if n > limit {
        let mb = (max_sealed as f64 / 1_000_000.0).max(0.1);
        return Err(Error::refused(
            codes::TOO_LARGE,
            format!("Your messages are too large to back up on this server, which keeps backups of up to {mb:.1} MB. Ask the person who runs it to raise the limit."),
        ));
    }
    Ok(n.max(MIN_BUCKET).next_power_of_two().min(limit))
}

/// Pads and encrypts. Refuses, with a plain sentence, when even the padded
/// minimum would not fit `max_sealed`.
pub fn seal(key: &[u8; 32], encoded: &Encoded, max_sealed: u64) -> Result<Vec<u8>> {
    let target = padded_len(encoded.bytes.len() as u64, max_sealed)? as usize;
    let mut plain = Vec::with_capacity(target);
    plain.extend_from_slice(&encoded.bytes);
    plain.resize(target, 0);
    let sealed = blob::seal_with_key(key, &plain)?;
    debug_assert!(sealed.len() as u64 <= max_sealed);
    Ok(sealed)
}

fn unopenable() -> Error {
    Error::Crypto(UNOPENABLE_SENTENCE.into())
}

/// Decrypts, checks the header and padding, and returns the uncompressed
/// JSON body. Fails closed: any change, truncation, wrong key, unknown
/// layout or non-zero padding is an error, and nothing partial comes back.
pub fn unseal(key: &[u8; 32], sealed: &[u8]) -> Result<Vec<u8>> {
    let plain = blob::open(key, sealed).map_err(|_| unopenable())?;
    if plain.len() < HEADER || &plain[..8] != MAGIC {
        return Err(unopenable());
    }
    let (major, compression) = (plain[8], plain[10]);
    if major != FORMAT_MAJOR {
        return Err(if major > FORMAT_MAJOR { Error::refused(codes::NEWER, NEWER_SENTENCE) } else { unopenable() });
    }
    let len = u64::from_be_bytes(plain[20..28].try_into().map_err(|_| unopenable())?);
    let rest = &plain[HEADER..];
    if len > rest.len() as u64 {
        return Err(unopenable());
    }
    let (body, padding) = rest.split_at(len as usize);
    if padding.iter().any(|b| *b != 0) {
        return Err(unopenable());
    }
    match compression {
        COMPRESSION_NONE => Ok(body.to_vec()),
        COMPRESSION_DEFLATE => {
            let mut out = Vec::new();
            flate2::read::DeflateDecoder::new(body).take(MAX_INFLATED + 1).read_to_end(&mut out).map_err(|_| unopenable())?;
            if out.len() as u64 > MAX_INFLATED {
                return Err(unopenable());
            }
            Ok(out)
        }
        _ => Err(Error::refused(codes::NEWER, NEWER_SENTENCE)),
    }
}

/// [`unseal`], then parse. Checks the version inside the body as well.
pub fn open(key: &[u8; 32], sealed: &[u8]) -> Result<ArchiveDoc> {
    let json = unseal(key, sealed)?;
    let doc: ArchiveDoc = serde_json::from_slice(&json).map_err(|_| unopenable())?;
    if doc.v != FORMAT_MAJOR {
        return Err(Error::refused(codes::NEWER, NEWER_SENTENCE));
    }
    Ok(doc)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    fn msg(conv: &str, id: &str, text: &str, ts: u64) -> Message {
        Message {
            id: id.into(),
            conv_id: conv.into(),
            sender: "usender".into(),
            sender_device: String::new(),
            ts,
            kind: MsgKind::Text,
            text: text.into(),
            reply_to: None,
            attachments: Vec::new(),
            reactions: BTreeMap::new(),
            edited: false,
            deleted: false,
            state: MsgState::Received,
            delivered_to: Vec::new(),
            read_by: Vec::new(),
            expire_secs: 0,
            expires_at: None,
            system: None,
            read: true,
            n: 0,
        }
    }

    fn doc(n: usize, text: &str) -> ArchiveDoc {
        ArchiveDoc {
            v: FORMAT_MAJOR,
            user_id: "uowner".into(),
            convs: vec![ArchiveConv { id: "c1".into(), kind: ConvKind::Direct, title: None, members: vec!["uowner".into(), "usender".into()], created_at: 1, last_ts: 2, left: false }],
            contacts: vec![ArchiveContact { user_id: "usender".into(), username: "mira".into(), display_name: "Mira".into() }],
            messages: (0..n).map(|i| msg("c1", &format!("m{i:06}"), &format!("{text} {i}"), 1000 + i as u64)).collect(),
        }
    }

    #[test]
    fn compresses_then_round_trips() {
        let key = [7u8; 32];
        let d = doc(500, "the same words again and again");
        let json = serde_json::to_vec(&d).unwrap();
        let enc = encode(&d, 42).unwrap();
        assert_eq!(enc.bytes[10], COMPRESSION_DEFLATE);
        assert!(enc.bytes.len() * 4 < json.len(), "compressed {} of {}", enc.bytes.len(), json.len());
        let sealed = seal(&key, &enc, 64 * 1024 * 1024).unwrap();
        assert_eq!(unseal(&key, &sealed).unwrap(), json);
        let back = open(&key, &sealed).unwrap();
        assert_eq!(back.messages.len(), 500);
        assert_eq!(back.messages[499].text, "the same words again and again 499");
        assert_eq!(back.contacts, d.contacts);
        // The same content gives the same digest at another time.
        assert_eq!(encode(&d, 43).unwrap().digest, enc.digest);
        // A fresh nonce prefix every time: two seals of one archive differ.
        assert_ne!(seal(&key, &enc, 64 * 1024 * 1024).unwrap(), sealed);
    }

    #[test]
    fn pads_to_power_of_two_buckets_within_the_cap() {
        const MIB: u64 = 1024 * 1024;
        assert_eq!(padded_len(10, 64 * MIB).unwrap(), 64 * 1024);
        assert_eq!(padded_len(64 * 1024, 64 * MIB).unwrap(), 64 * 1024);
        assert_eq!(padded_len(64 * 1024 + 1, 64 * MIB).unwrap(), 128 * 1024);
        assert_eq!(padded_len(3 * MIB, 64 * MIB).unwrap(), 4 * MIB);
        // Past half the cap, the bucket is the cap itself, and it still fits.
        let top = padded_len(40 * MIB, 64 * MIB).unwrap();
        assert_eq!(top, max_plain(64 * MIB));
        assert!(sealed_len(top) <= 64 * MIB && sealed_len(top + 1) > 64 * MIB);
        assert_eq!(sealed_len(64 * 1024), 64 * 1024 + 19 + 16);
        for cap in [100_000u64, 200_000, 65_571, 1_000_003, 64 * MIB] {
            let p = max_plain(cap);
            assert!(sealed_len(p) <= cap, "{cap}");
            assert!(sealed_len(p + 1) > cap, "{cap}");
        }
        // A cap below the smallest bucket still works for a tiny archive.
        assert_eq!(padded_len(100, 1000).unwrap(), max_plain(1000));
        let err = padded_len(70 * MIB, 64 * MIB).unwrap_err();
        assert_eq!(err.code(), codes::TOO_LARGE);
        assert!(err.host_message().contains("67.1 MB"), "{}", err.host_message());
    }

    #[test]
    fn refuses_to_build_past_the_cap() {
        let d = doc(1, "x");
        let enc = encode(&d, 0).unwrap();
        assert_eq!(seal(&[1u8; 32], &enc, 30).unwrap_err().code(), codes::TOO_LARGE);
    }

    #[test]
    fn fails_closed_on_tampering_truncation_and_the_wrong_key() {
        let key = [9u8; 32];
        let sealed = seal(&key, &encode(&doc(3, "hello"), 1).unwrap(), 1 << 20).unwrap();
        assert!(open(&key, &sealed).is_ok());
        for i in [0, 18, 19, 100, sealed.len() / 2, sealed.len() - 1] {
            let mut bad = sealed.clone();
            bad[i] ^= 0x80;
            assert_eq!(open(&key, &bad).unwrap_err().code(), "crypto", "byte {i}");
        }
        for cut in [0, 19, 34, sealed.len() - 16, sealed.len() - 1] {
            assert_eq!(open(&key, &sealed[..cut]).unwrap_err().code(), "crypto", "cut at {cut}");
        }
        let mut longer = sealed.clone();
        longer.extend_from_slice(&[0u8; 16]);
        assert_eq!(open(&key, &longer).unwrap_err().code(), "crypto");
        // Another account's key.
        assert_eq!(open(&key_for(&[1u8; 32]), &sealed).unwrap_err().code(), "crypto");
        assert_ne!(key_for(&[1u8; 32]), key_for(&[2u8; 32]));
    }

    fn reseal(key: &[u8; 32], plain: &[u8]) -> Vec<u8> {
        blob::seal_with_key(key, plain).unwrap()
    }

    #[test]
    fn refuses_unknown_versions_and_bad_layouts_loudly() {
        let key = [3u8; 32];
        let enc = encode(&doc(2, "hi"), 1).unwrap();
        let mut plain = enc.bytes.clone();
        plain.resize(64 * 1024, 0);

        let mut newer = plain.clone();
        newer[8] = FORMAT_MAJOR + 1;
        let err = open(&key, &reseal(&key, &newer)).unwrap_err();
        assert_eq!((err.code(), err.host_message().as_str()), (codes::NEWER, NEWER_SENTENCE));

        // A newer minor version opens.
        let mut minor = plain.clone();
        minor[9] = FORMAT_MINOR + 3;
        assert!(open(&key, &reseal(&key, &minor)).is_ok());

        let mut magic = plain.clone();
        magic[0] = b'X';
        assert_eq!(open(&key, &reseal(&key, &magic)).unwrap_err().code(), "crypto");
        let mut padding = plain.clone();
        *padding.last_mut().unwrap() = 1;
        assert_eq!(open(&key, &reseal(&key, &padding)).unwrap_err().code(), "crypto");
        let mut long = plain.clone();
        long[20..28].copy_from_slice(&(1u64 << 40).to_be_bytes());
        assert_eq!(open(&key, &reseal(&key, &long)).unwrap_err().code(), "crypto");
        let mut body_version = serde_json::to_value(doc(1, "a")).unwrap();
        body_version["v"] = serde_json::json!(FORMAT_MAJOR + 1);
        let mut raw = MAGIC.to_vec();
        let json = serde_json::to_vec(&body_version).unwrap();
        raw.extend_from_slice(&[FORMAT_MAJOR, 0, COMPRESSION_NONE, 0]);
        raw.extend_from_slice(&0u64.to_be_bytes());
        raw.extend_from_slice(&(json.len() as u64).to_be_bytes());
        raw.extend_from_slice(&json);
        assert_eq!(open(&key, &reseal(&key, &raw)).unwrap_err().code(), codes::NEWER);
    }

    #[test]
    fn keeps_only_settled_text_that_is_meant_to_stay() {
        let base = msg("c", "m", "t", 1);
        assert!(keep(&base));
        let mut m = base.clone();
        m.deleted = true;
        assert!(!keep(&m));
        let mut m = base.clone();
        m.expire_secs = 30;
        assert!(!keep(&m));
        let mut m = base.clone();
        m.kind = MsgKind::System;
        assert!(!keep(&m));
        let mut m = base.clone();
        m.state = MsgState::Sending;
        assert!(!keep(&m));
        let mut m = base;
        m.state = MsgState::Failed;
        assert!(keep(&m));
    }

    /// Sizes for the report: `cargo test -p miisiij-core --release --lib
    /// archive::tests::sizes -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn sizes() {
        let key = [5u8; 32];
        for (label, n) in [("small (200 messages)", 200usize), ("medium (5,000)", 5_000), ("large (50,000)", 50_000), ("very large (200,000)", 200_000)] {
            let mut d = doc(n, "");
            let words = ["kumusta", "see you at dinner", "ok", "the train is late again, I will call when I get there", "😂", "did you eat?"];
            for (i, m) in d.messages.iter_mut().enumerate() {
                m.text = format!("{} {}", words[i % words.len()], i % 97);
                m.sender = if i % 3 == 0 { "uowneraaaaaaaaaaaaaaaaaaaaa".into() } else { "usenderbbbbbbbbbbbbbbbbbbbb".into() };
                m.id = format!("{:032x}", i as u128 * 0x9e3779b97f4a7c15);
            }
            let json = serde_json::to_vec(&d).unwrap().len();
            let t = std::time::Instant::now();
            let enc = encode(&d, 0).unwrap();
            let sealed = seal(&key, &enc, 64 * 1024 * 1024).unwrap();
            let took = t.elapsed();
            println!("{label}: json {json} B, compressed {} B, stored {} B, build {:?}", enc.bytes.len(), sealed.len(), took);
        }
    }
}
