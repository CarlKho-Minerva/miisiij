//! The engine's own state, as it is stored locally (always encrypted at
//! rest by the store) and as it is shown to hosts.

use crate::content::{Attachment, Content, ConvKind};
use miisiij_proto::{b64, CommitMeta, DeviceCert, Notify};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Serialize, Deserialize, Clone)]
pub struct Account {
    pub server: String,
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    pub device_id: String,
    pub device_name: String,
    #[serde(with = "b64")]
    pub aik_secret: Vec<u8>,
    #[serde(with = "b64")]
    pub sig_private: Vec<u8>,
    #[serde(with = "b64")]
    pub sig_public: Vec<u8>,
    pub token: String,
    pub cert: DeviceCert,
    /// The conversation that holds only this account's own devices.
    pub own_group: String,
    pub created_at: u64,
    #[serde(default = "yes")]
    pub read_receipts: bool,
    #[serde(default)]
    pub kp_checked_at: u64,
    /// Names of this account's devices, synced between them. Never sent to
    /// the server.
    #[serde(default)]
    pub device_names: BTreeMap<String, String>,
}

fn yes() -> bool {
    true
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Conversation {
    pub id: String,
    pub kind: ConvKind,
    #[serde(default)]
    pub title: Option<String>,
    pub created_at: u64,
    #[serde(default)]
    pub last_ts: u64,
    #[serde(default)]
    pub unread: u32,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub disappear_secs: u32,
    /// This device is no longer in the conversation.
    #[serde(default)]
    pub left: bool,
    #[serde(default)]
    pub read_up_to_ts: u64,
    /// Set when an unverifiable device was added: the conversation is frozen
    /// on this device rather than continuing with an untrusted member.
    #[serde(default)]
    pub blocked: Option<String>,
    /// User ids in the conversation, kept in step with the MLS roster.
    #[serde(default)]
    pub members: Vec<String>,
    /// When this device last replaced its own key material in the
    /// conversation (unix ms). Drives the periodic key refresh.
    #[serde(default)]
    pub rekeyed_at: u64,
    /// A "leave" request that has been built but not yet confirmed by the
    /// server. Kept so that trying again repeats the identical request.
    #[serde(default)]
    pub leave_req: Option<SavedSend>,
    /// Brought back from the message archive and waiting for the people in
    /// it to let this device back in. `left` is true meanwhile; the welcome
    /// clears both.
    #[serde(default)]
    pub restored: bool,
}

/// A request kept so it can be repeated unchanged.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct SavedSend {
    pub msg_id: String,
    pub epoch: u64,
    #[serde(with = "b64")]
    pub payload: Vec<u8>,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MsgKind {
    Text,
    /// A local notice: membership, security or call log.
    System,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum MsgState {
    Sending,
    Sent,
    Failed,
    Received,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Message {
    pub id: String,
    pub conv_id: String,
    /// User id of the sender; empty for system notices.
    pub sender: String,
    #[serde(default)]
    pub sender_device: String,
    /// Ordering time: server receive time in ms (local time until sent).
    pub ts: u64,
    pub kind: MsgKind,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub reply_to: Option<String>,
    #[serde(default)]
    pub attachments: Vec<Attachment>,
    /// user id -> emoji list
    #[serde(default)]
    pub reactions: BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub edited: bool,
    #[serde(default)]
    pub deleted: bool,
    pub state: MsgState,
    #[serde(default)]
    pub delivered_to: Vec<String>,
    #[serde(default)]
    pub read_by: Vec<String>,
    #[serde(default)]
    pub expire_secs: u32,
    /// Local deletion deadline, unix ms, once the timer has started.
    #[serde(default)]
    pub expires_at: Option<u64>,
    /// Machine-readable tag for system notices (`member_added`,
    /// `device_added`, `call_missed`, ...), so hosts can localise.
    #[serde(default)]
    pub system: Option<String>,
    /// True once this device has shown the message as read.
    #[serde(default)]
    pub read: bool,
    /// Order in which this device first saw the message. Breaks ties when
    /// two messages carry the same server millisecond.
    #[serde(default)]
    pub n: u64,
}

#[derive(Serialize, Deserialize, Clone)]
pub struct OutboxItem {
    pub oid: u64,
    pub conv_id: String,
    pub content: Content,
    /// Idempotency key for the server.
    pub msg_id: String,
    #[serde(default)]
    pub notify: Notify,
    /// Ciphertext already produced for `epoch`, re-sent unchanged on retry.
    #[serde(default)]
    pub cached: Option<CachedCipher>,
    #[serde(default)]
    pub attempts: u32,
    /// The local message this item delivers, if it is a visible message.
    #[serde(default)]
    pub local_msg: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
pub struct CachedCipher {
    pub epoch: u64,
    #[serde(with = "b64")]
    pub payload: Vec<u8>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Contact {
    pub user_id: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default, with = "b64")]
    pub aik_pub: Vec<u8>,
    #[serde(default)]
    pub verified: bool,
    #[serde(default)]
    pub first_seen: u64,
    /// Blocked by this account: their direct messages and calls are dropped
    /// on arrival and the conversation with them is hidden.
    #[serde(default)]
    pub blocked: bool,
}

/// A commit that has been staged locally and handed to the server but not
/// yet confirmed. Kept on disk so a crash or a lost response cannot leave
/// this device behind the group.
#[derive(Serialize, Deserialize, Clone)]
pub struct PendingCommit {
    pub group_id: String,
    pub msg_id: String,
    pub epoch: u64,
    #[serde(with = "b64")]
    pub payload: Vec<u8>,
    pub meta: CommitMeta,
}

#[derive(Serialize, Deserialize, Clone)]
pub struct PendingLink {
    pub server: String,
    pub link_id: String,
    pub device_id: String,
    pub device_name: String,
    #[serde(with = "b64")]
    pub sig_private: Vec<u8>,
    #[serde(with = "b64")]
    pub sig_public: Vec<u8>,
    #[serde(with = "b64")]
    pub hpke_private: Vec<u8>,
    #[serde(with = "b64")]
    pub hpke_public: Vec<u8>,
}

/// What a new device shows as a QR code.
#[derive(Serialize, Deserialize, Clone)]
pub struct LinkOffer {
    pub server: String,
    pub link_id: String,
    pub device_id: String,
    #[serde(with = "b64")]
    pub sig_public: Vec<u8>,
    #[serde(with = "b64")]
    pub hpke_public: Vec<u8>,
}

/// What an existing device seals to the new one.
#[derive(Serialize, Deserialize, Clone)]
pub struct LinkBundle {
    pub cert: DeviceCert,
    #[serde(with = "b64")]
    pub aik_secret: Vec<u8>,
    pub username: String,
    pub display_name: String,
    pub own_group: String,
}

/// This device's message-archive switch and what it last did. Stored on
/// the device only; the switch itself is synced to the account's other
/// devices through their own conversation (last change wins).
#[derive(Serialize, Deserialize, Clone, Debug, Default)]
pub struct ArchiveSettings {
    #[serde(default)]
    pub enabled: bool,
    /// When the switch last changed (unix ms), here or on another device.
    #[serde(default)]
    pub changed_at: u64,
    /// When the server copy was last confirmed up to date (unix ms).
    #[serde(default)]
    pub last_success: Option<u64>,
    #[serde(default)]
    pub last_attempt: Option<u64>,
    /// Bytes of this device's last upload, as stored.
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub last_error: Option<String>,
    /// SHA-256 (hex) of the content of this device's last upload.
    #[serde(default)]
    pub digest: Option<String>,
    /// The server's tag for this device's last upload.
    #[serde(default)]
    pub version: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
pub struct RecoveryPayload {
    #[serde(with = "b64")]
    pub aik_secret: Vec<u8>,
    pub username: String,
    pub display_name: String,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CallPhase {
    /// Someone is calling this device.
    Ringing,
    /// This device is calling.
    Outgoing,
    Active,
    Ended,
}

/// A call. Held in memory only: the media key is never written to disk.
#[derive(Serialize, Clone, Debug)]
pub struct CallState {
    pub call_id: String,
    pub conv_id: String,
    pub video: bool,
    #[serde(with = "b64")]
    pub key: Vec<u8>,
    pub key_index: u32,
    pub from_user: String,
    pub started_ts: u64,
    pub phase: CallPhase,
    /// Why it ended: `declined`, `missed`, `hangup`, `elsewhere`.
    pub ended: Option<String>,
    /// True if this device joined the media session.
    pub joined: bool,
}

/// Something the host should react to. Returned with every engine call.
#[derive(Serialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Event {
    ConvUpdated { conv_id: String },
    ConvRemoved { conv_id: String },
    MsgAdded { conv_id: String, id: String },
    MsgUpdated { conv_id: String, id: String },
    MsgRemoved { conv_id: String, id: String },
    Typing { conv_id: String, user_id: String, on: bool },
    CallIncoming { call: CallState },
    CallUpdated { call: CallState },
    /// A username now points at a different identity than before.
    IdentityChanged { username: String, old_user_id: String, new_user_id: String },
    /// A security-relevant change that the person should see.
    SecurityNotice { conv_id: String, code: String, detail: String },
    ContactUpdated { user_id: String },
    DevicesChanged { user_id: String },
    /// This device was revoked or the account was deleted.
    SignedOut,
    /// The local store failed; the engine refuses further work.
    StorageFailed { message: String },
    /// A message arrived that could not be decrypted. Nothing is shown.
    Undecryptable { conv_id: String },
}

/// An invitation to a group, made by this account. Whoever presents the
/// token (from the invitation link's fragment) to one of this account's
/// devices is added to the group, until it runs out or expires.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct GroupInvite {
    pub token: String,
    pub conv_id: String,
    /// Unix milliseconds.
    pub expires_at: u64,
    pub uses_left: u32,
}
