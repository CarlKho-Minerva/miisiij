//! Miisiij wire protocol, version 1.
//!
//! These are the types that cross the network between a client and the
//! Miisiij server. Everything the server stores or forwards on behalf of a
//! conversation is opaque ciphertext (`payload` fields): the server never
//! sees message plaintext, attachment keys, identity private keys or call
//! keys. See PROTOCOL.md at the repository root for the prose description.
//!
//! Binary fields are base64url without padding inside JSON.

use serde::{Deserialize, Serialize};

/// Application protocol version carried in `X-Miisiij-Protocol` and in the
/// WebSocket hello. Bump on any incompatible wire change.
pub const PROTOCOL_VERSION: u32 = 1;

/// Domain-separation labels. Never reuse a label for a different purpose.
pub mod labels {
    pub const USER_ID: &[u8] = b"miisiij/user-id/v1";
    pub const DEVICE_CERT: &[u8] = b"miisiij/device-cert/v1";
    pub const REVOCATION: &[u8] = b"miisiij/device-revocation/v1";
    pub const SAFETY_NUMBER: &[u8] = b"miisiij/safety-number/v1";
    pub const LINK: &[u8] = b"miisiij/device-link/v1";
    pub const BACKUP: &[u8] = b"miisiij/account-backup/v1";
    /// The key that encrypts a person's message archive, derived from the
    /// account identity key's secret, so every device of the account and a
    /// device restored with the recovery kit derive the same key.
    pub const ARCHIVE: &[u8] = b"miisiij/archive-key/v1";
}

/// serde helper: `Vec<u8>` as base64url (no padding).
pub mod b64 {
    use base64::engine::general_purpose::URL_SAFE_NO_PAD;
    use base64::Engine;
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn encode(bytes: &[u8]) -> String {
        URL_SAFE_NO_PAD.encode(bytes)
    }
    pub fn decode(s: &str) -> Result<Vec<u8>, base64::DecodeError> {
        URL_SAFE_NO_PAD.decode(s.trim_end_matches('='))
    }
    // serde's `with` attribute fixes this signature.
    #[allow(clippy::ptr_arg)]
    pub fn serialize<S: Serializer>(v: &Vec<u8>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&encode(v))
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let s = String::deserialize(d)?;
        decode(&s).map_err(serde::de::Error::custom)
    }
}

/// Length-prefixed concatenation used for every signed structure, so that
/// field boundaries are unambiguous.
pub fn signing_input(label: &[u8], fields: &[&[u8]]) -> Vec<u8> {
    let mut out = Vec::with_capacity(label.len() + fields.iter().map(|f| f.len() + 4).sum::<usize>() + 4);
    out.extend_from_slice(&(label.len() as u32).to_be_bytes());
    out.extend_from_slice(label);
    for f in fields {
        out.extend_from_slice(&(f.len() as u32).to_be_bytes());
        out.extend_from_slice(f);
    }
    out
}

// ---------------------------------------------------------------------------
// Identity
// ---------------------------------------------------------------------------

/// A device certificate: the account identity key (AIK, Ed25519) vouches for
/// one device signature key. `user_id` is self-certifying: it is derived from
/// `aik_pub` (see `miisiij-core::identity::user_id_from_aik`), so a server
/// cannot swap the identity key behind a user id.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct DeviceCert {
    pub user_id: String,
    pub device_id: String,
    #[serde(with = "b64")]
    pub aik_pub: Vec<u8>,
    /// The device's MLS signature public key (Ed25519).
    #[serde(with = "b64")]
    pub sig_pub: Vec<u8>,
    /// Unix seconds.
    pub created_at: u64,
    /// Ed25519 signature by the AIK over `DeviceCert::signing_input`.
    #[serde(with = "b64")]
    pub aik_sig: Vec<u8>,
}

impl DeviceCert {
    pub fn signing_input(&self) -> Vec<u8> {
        signing_input(
            labels::DEVICE_CERT,
            &[
                self.user_id.as_bytes(),
                self.device_id.as_bytes(),
                &self.aik_pub,
                &self.sig_pub,
                &self.created_at.to_be_bytes(),
            ],
        )
    }
}

/// An AIK-signed statement that a device is no longer trusted.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Revocation {
    pub user_id: String,
    pub device_id: String,
    pub revoked_at: u64,
    #[serde(with = "b64")]
    pub aik_sig: Vec<u8>,
}

impl Revocation {
    pub fn signing_input(&self) -> Vec<u8> {
        signing_input(
            labels::REVOCATION,
            &[self.user_id.as_bytes(), self.device_id.as_bytes(), &self.revoked_at.to_be_bytes()],
        )
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct UserInfo {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    #[serde(with = "b64")]
    pub aik_pub: Vec<u8>,
    pub devices: Vec<DeviceCert>,
    #[serde(default)]
    pub revoked: Vec<Revocation>,
}

// ---------------------------------------------------------------------------
// Accounts, invitations, devices
// ---------------------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CreateInviteReq {
    /// How many accounts may be created with this code (default 1).
    #[serde(default)]
    pub max_uses: Option<u32>,
    /// Seconds until the code expires (default 7 days).
    #[serde(default)]
    pub expires_in: Option<u64>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CreateInviteResp {
    pub code: String,
    pub expires_at: u64,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct InviteInfo {
    pub valid: bool,
    /// Who created the invitation, if it was created by a user.
    #[serde(default)]
    pub inviter: Option<InviterInfo>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct InviterInfo {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct RegisterReq {
    /// The invitation code. An empty string means "no invitation": the
    /// server then applies its open sign-up rules (see `ServerInfo::open_signup`).
    pub invite: String,
    pub username: String,
    pub display_name: String,
    pub cert: DeviceCert,
    pub key_packages: Vec<KeyPackageUpload>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct RegisterResp {
    pub user_id: String,
    pub device_id: String,
    /// Bearer token for this device. Shown once.
    pub token: String,
}

/// Add a device to an existing account. Authenticated by the certificate
/// itself: only a holder of the AIK private key can produce it. The server
/// rejects a `device_id` it has seen before and a `created_at` older than
/// ten minutes.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct AddDeviceReq {
    pub cert: DeviceCert,
    pub key_packages: Vec<KeyPackageUpload>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct UpdateProfileReq {
    pub display_name: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct KeyPackageUpload {
    /// TLS-serialized MLS KeyPackage (as an MLSMessage).
    #[serde(with = "b64")]
    pub kp: Vec<u8>,
    #[serde(default)]
    pub last_resort: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct UploadKeyPackagesReq {
    pub key_packages: Vec<KeyPackageUpload>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct KeyPackageCount {
    pub one_time: u32,
    pub last_resort: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ClaimKeyPackagesReq {
    pub device_ids: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ClaimedKeyPackage {
    pub device_id: String,
    #[serde(with = "b64")]
    pub kp: Vec<u8>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ClaimKeyPackagesResp {
    pub key_packages: Vec<ClaimedKeyPackage>,
}

// ---------------------------------------------------------------------------
// Device linking rendezvous
// ---------------------------------------------------------------------------

/// Stored by an existing device at `PUT /v1/link/{link_id}`; fetched once by
/// the new device at `GET /v1/link/{link_id}`. `sealed` is HPKE ciphertext to
/// the new device's ephemeral key; the server cannot read it.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct LinkBlob {
    #[serde(with = "b64")]
    pub sealed: Vec<u8>,
}

// ---------------------------------------------------------------------------
// Groups and message delivery
// ---------------------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    /// MLS application message (PrivateMessage).
    App,
    /// MLS commit. Advances the group epoch on the server.
    Commit,
    /// MLS proposal.
    Proposal,
    /// MLS Welcome for one newly added device.
    Welcome,
    /// A server-generated notice (JSON `Notice` in `payload`). Not encrypted,
    /// carries no conversation content.
    Notice,
}

/// What kind of wake-up the server may send to offline recipients. The push
/// itself never carries content.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum Notify {
    #[default]
    None,
    Message,
    Call,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CreateGroupReq {
    /// Random 16 bytes, hex. Chosen by the creator; equals the MLS group id.
    pub group_id: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct AddedDevice {
    pub device_id: String,
    #[serde(with = "b64")]
    pub welcome: Vec<u8>,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct CommitMeta {
    /// Devices this commit adds, each with its Welcome.
    #[serde(default)]
    pub add: Vec<AddedDevice>,
    /// Devices this commit removes.
    #[serde(default)]
    pub remove: Vec<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct SendReq {
    /// Idempotency key: random, unique per logical send. A retry with the
    /// same `msg_id` from the same device returns the original result and is
    /// not delivered twice.
    pub msg_id: String,
    pub group_id: String,
    /// The sender's MLS epoch when the payload was created. The server
    /// rejects the send with 409 if this is not the group's current epoch.
    pub epoch: u64,
    pub kind: Kind,
    #[serde(with = "b64")]
    pub payload: Vec<u8>,
    /// Deliver only to devices connected right now; never stored.
    #[serde(default)]
    pub ephemeral: bool,
    /// Required when `kind` is `commit`.
    #[serde(default)]
    pub commit: Option<CommitMeta>,
    #[serde(default)]
    pub notify: Notify,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct SendResp {
    /// Server time, unix milliseconds.
    pub ts: u64,
    /// The group epoch after this send (epoch + 1 for an accepted commit).
    pub epoch: u64,
}

/// Body of a 409 response to `SendReq`.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct EpochConflict {
    pub current_epoch: u64,
}

/// One item in a device's mailbox.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Envelope {
    /// Per-device, strictly increasing, gap-free for stored items.
    /// Ephemeral items carry `seq = 0` and are never stored.
    pub seq: u64,
    pub group_id: String,
    pub sender_device: String,
    pub kind: Kind,
    pub epoch: u64,
    #[serde(with = "b64")]
    pub payload: Vec<u8>,
    /// Server receive time, unix milliseconds.
    pub ts: u64,
    #[serde(default)]
    pub ephemeral: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct MailboxResp {
    pub items: Vec<Envelope>,
    /// True when more items remain after this page.
    pub more: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct AckReq {
    /// Delete every stored item with `seq <= up_to`.
    pub up_to: u64,
}

/// Server notices (`Kind::Notice` payload, JSON).
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Notice {
    /// A user this device shares a group with added or revoked a device.
    DevicesChanged { user_id: String },
}

/// Frames the server sends on the WebSocket.
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ServerFrame {
    Hello { protocol: u32, server_ts: u64 },
    Env { e: Envelope },
    Pong,
}

/// Frames a client sends on the WebSocket.
#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum ClientFrame {
    Ping,
}

// ---------------------------------------------------------------------------
// Blobs (encrypted attachments), backup, calls, push
// ---------------------------------------------------------------------------

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct BlobResp {
    pub blob_id: String,
    pub expires_at: u64,
}

/// Answer to `PUT /v1/archive`.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct ArchivePutResp {
    /// Random tag of the stored copy. A later upload gets a new one, so a
    /// device can tell whether the copy on the server is still its own.
    pub version: String,
    /// Bytes stored.
    pub size: u64,
    /// Unix seconds.
    pub updated_at: u64,
}

/// Answer to `GET /v1/archive/info`: what the server holds for the
/// caller's account.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
pub struct ArchiveInfo {
    /// An archive is stored.
    pub exists: bool,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub size: u64,
    /// Unix seconds.
    #[serde(default)]
    pub updated_at: u64,
    /// A recovery record (`PUT /v1/backup`) is stored for this account, so a
    /// person who loses every device can get the identity key back and open
    /// the archive.
    #[serde(default)]
    pub recovery: bool,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CallJoinReq {
    pub group_id: String,
    /// Random id chosen by the caller and shared inside the encrypted ring.
    pub call_id: String,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CallJoinResp {
    /// LiveKit WebSocket URL.
    pub url: String,
    /// LiveKit access token for this device, valid for this one room.
    pub token: String,
    pub room: String,
    /// The LiveKit participant identity the server assigned
    /// (`{user_id}:{device_id}`).
    pub identity: String,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct PushRegisterReq {
    /// "ios" | "android" | "web"
    pub platform: String,
    /// "development" | "production" (APNs environment).
    #[serde(default)]
    pub environment: Option<String>,
    #[serde(default)]
    pub apns_token: Option<String>,
    #[serde(default)]
    pub apns_voip_token: Option<String>,
    #[serde(default)]
    pub fcm_token: Option<String>,
    /// iOS bundle id, so the server picks the right APNs topic.
    #[serde(default)]
    pub bundle_id: Option<String>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ServerInfo {
    pub name: String,
    pub protocol: u32,
    pub version: String,
    /// Largest encrypted attachment the server accepts, in bytes.
    pub max_blob_bytes: u64,
    pub calls_enabled: bool,
    pub push: PushInfo,
    /// True when this server lets a person create an account without an
    /// invitation right now: the owner has turned open sign-up on and the
    /// account cap is not reached. An older server omits the field, which
    /// reads as false, so a client never offers a door that is shut.
    #[serde(default)]
    pub open_signup: bool,
    /// Largest message archive the server keeps for one account, in bytes.
    /// 0 means this server keeps no archives (an older server omits the
    /// field, which reads as 0).
    #[serde(default)]
    pub max_archive_bytes: u64,
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct PushInfo {
    pub apns: bool,
    pub fcm: bool,
}

/// Error codes added after the first release, shared by the server and the
/// engine so the two cannot drift apart. The older codes are listed in
/// PROTOCOL.md.
pub mod codes {
    /// `POST /v1/register` with no invitation while open sign-up is off, or
    /// when the server cannot tell where the request came from.
    pub const SIGNUP_CLOSED: &str = "signup_closed";
    /// `POST /v1/register` with no invitation when the server already holds
    /// as many accounts as its owner allows for open sign-up.
    pub const SIGNUP_FULL: &str = "signup_full";
    /// `POST /v1/register` with no invitation when this network address has
    /// used its allowance of new accounts for the day.
    pub const SIGNUP_LIMITED: &str = "signup_limited";
    /// `POST /v1/blobs` when the server's total attachment storage is full.
    pub const STORAGE_FULL: &str = "storage_full";
    /// `POST /v1/blobs` when this account's own attachment allowance is used up.
    pub const ACCOUNT_STORAGE_FULL: &str = "account_storage_full";
}

/// Uniform error body for non-2xx responses.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct ApiError {
    /// Stable machine-readable code, for example `invite_invalid`,
    /// `username_taken`, `unauthorized`, `not_member`, `epoch_conflict`,
    /// `too_large`, `rate_limited`, `not_found`, `bad_request`, and the
    /// ones in [`codes`].
    pub code: String,
    pub message: String,
    #[serde(default)]
    pub current_epoch: Option<u64>,
}

// ---------------------------------------------------------------------------
// Identity checks shared by the server and every client
// ---------------------------------------------------------------------------

pub mod identity {
    use super::{labels, signing_input, DeviceCert, Revocation};
    use ed25519_dalek::{Signature, Verifier, VerifyingKey};
    use sha2::{Digest, Sha256};

    /// Lowercase RFC 4648 base32 without padding.
    pub fn base32_lower(data: &[u8]) -> String {
        const ALPHABET: &[u8; 32] = b"abcdefghijklmnopqrstuvwxyz234567";
        let mut out = String::with_capacity(data.len() * 8 / 5 + 1);
        let mut buffer: u32 = 0;
        let mut bits = 0u32;
        for &b in data {
            buffer = (buffer << 8) | b as u32;
            bits += 8;
            while bits >= 5 {
                bits -= 5;
                out.push(ALPHABET[((buffer >> bits) & 31) as usize] as char);
            }
        }
        if bits > 0 {
            out.push(ALPHABET[((buffer << (5 - bits)) & 31) as usize] as char);
        }
        out
    }

    /// The self-certifying user id for an account identity public key.
    pub fn user_id_from_aik(aik_pub: &[u8]) -> String {
        let digest = Sha256::digest(signing_input(labels::USER_ID, &[aik_pub]));
        format!("u{}", base32_lower(&digest[..16]))
    }

    pub fn verify_ed25519(public: &[u8], message: &[u8], signature: &[u8]) -> bool {
        let Ok(pk) = <[u8; 32]>::try_from(public) else { return false };
        let Ok(sig) = <[u8; 64]>::try_from(signature) else { return false };
        let Ok(vk) = VerifyingKey::from_bytes(&pk) else { return false };
        vk.verify(message, &Signature::from_bytes(&sig)).is_ok()
    }

    /// True when the certificate's user id is derived from its identity key
    /// and the identity key's signature over the certificate is valid.
    pub fn verify_cert(cert: &DeviceCert) -> bool {
        cert.user_id == user_id_from_aik(&cert.aik_pub)
            && cert.sig_pub.len() == 32
            && is_device_id(&cert.device_id)
            && verify_ed25519(&cert.aik_pub, &cert.signing_input(), &cert.aik_sig)
    }

    /// True when the revocation is signed by the identity key behind
    /// `aik_pub` and names a user id derived from it.
    pub fn verify_revocation(rev: &Revocation, aik_pub: &[u8]) -> bool {
        rev.user_id == user_id_from_aik(aik_pub)
            && verify_ed25519(aik_pub, &rev.signing_input(), &rev.aik_sig)
    }

    /// `d` followed by 32 lowercase hex characters.
    pub fn is_device_id(s: &str) -> bool {
        s.len() == 33 && s.starts_with('d') && s[1..].bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }

    /// 32 lowercase hex characters (group ids, link ids, call ids).
    pub fn is_hex_id(s: &str) -> bool {
        s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    }

    /// `[a-z0-9_]{3,24}`
    pub fn is_username(s: &str) -> bool {
        (3..=24).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn server_info_from_an_older_server_reads_as_closed() {
        let old = r#"{"name":"x","protocol":1,"version":"0.1.0","max_blob_bytes":1,"calls_enabled":false,"push":{"apns":false,"fcm":false}}"#;
        let info: ServerInfo = serde_json::from_str(old).unwrap();
        assert!(!info.open_signup);
        let mut new = info.clone();
        new.open_signup = true;
        let text = serde_json::to_string(&new).unwrap();
        assert!(text.contains(r#""open_signup":true"#));
        // An older client ignores the field it does not know.
        let v: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(v["name"], "x");
    }
}
