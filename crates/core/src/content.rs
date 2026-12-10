//! The application message format: what travels inside an MLS application
//! message. JSON, versioned by `v`. Everything here is end-to-end encrypted.

use miisiij_proto::b64;
use serde::{Deserialize, Serialize};

pub const CONTENT_VERSION: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Content {
    pub v: u32,
    /// Random 16 bytes, hex. The message id for text; a nonce otherwise.
    pub id: String,
    /// Sender's clock, unix milliseconds. Display only; ordering uses server time.
    pub ts: u64,
    #[serde(flatten)]
    pub body: Body,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ConvKind {
    /// Two people.
    Direct,
    Group,
    /// One person's own devices: carries account sync, never shown as a chat.
    Own,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "t", rename_all = "snake_case")]
pub enum Body {
    /// Conversation metadata. Sent after creation and after every add.
    Meta {
        kind: ConvKind,
        #[serde(default)]
        title: Option<String>,
        #[serde(default)]
        disappear_secs: u32,
    },
    Text {
        text: String,
        #[serde(default)]
        reply_to: Option<String>,
        #[serde(default)]
        attachments: Vec<Attachment>,
        /// Seconds after which every copy deletes this message. 0 is never.
        #[serde(default)]
        expire_secs: u32,
    },
    Edit {
        target: String,
        text: String,
    },
    Delete {
        target: String,
    },
    Reaction {
        target: String,
        emoji: String,
        #[serde(default)]
        remove: bool,
    },
    Receipt {
        #[serde(default)]
        delivered: Vec<String>,
        #[serde(default)]
        read: Vec<String>,
    },
    Typing {
        on: bool,
    },
    Call {
        call_id: String,
        action: CallAction,
        #[serde(default)]
        video: bool,
        /// The media frame-encryption key. Present on `ring` and `key`.
        #[serde(default, with = "opt_b64")]
        key: Option<Vec<u8>>,
        #[serde(default)]
        key_index: u32,
    },
    /// Who the sender says they are. Self-asserted; shown unverified until
    /// the safety number is checked.
    Profile {
        username: String,
        display_name: String,
    },
    /// "Please add me to the group this invitation was for." Sent to the
    /// person who made the invitation, in the direct conversation with them.
    /// The token came from the invitation link's fragment, which the server
    /// never sees.
    JoinRequest {
        token: String,
    },
    /// Own-devices conversation only.
    Sync(SyncMsg),
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CallAction {
    Ring,
    Accept,
    Decline,
    Hangup,
    /// A new media key for a call in progress.
    Key,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(tag = "s", rename_all = "snake_case")]
pub enum SyncMsg {
    Read { conv_id: String, up_to_ts: u64 },
    Verified { user_id: String, verified: bool },
    Blocked { user_id: String, blocked: bool },
    Muted { conv_id: String, muted: bool },
    DeviceName { device_id: String, name: String },
    Contact { user_id: String, username: String, display_name: String },
    /// Conversation titles, contacts and settings for a newly linked device.
    Snapshot { json: String },
    /// Message history for a newly linked device, as an encrypted blob.
    History { blob: Attachment },
    /// A group invitation made on one device, so any of the account's
    /// devices can let the invited person in.
    GroupInvite { token: String, conv_id: String, expires_at: u64, uses_left: u32 },
    /// The message-archive switch, turned on or off on one device at `at`
    /// (unix ms). The latest change wins on every device.
    Archive { on: bool, at: u64 },
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Attachment {
    pub blob_id: String,
    #[serde(with = "b64")]
    pub key: Vec<u8>,
    /// SHA-256 of the ciphertext.
    #[serde(with = "b64")]
    pub sha256: Vec<u8>,
    /// Plaintext size in bytes.
    pub size: u64,
    pub mime: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub width: u32,
    #[serde(default)]
    pub height: u32,
    #[serde(default)]
    pub duration_ms: u32,
    /// True for a recorded voice message.
    #[serde(default)]
    pub voice: bool,
    /// Voice-message waveform, one byte per bar.
    #[serde(default, with = "b64")]
    pub waveform: Vec<u8>,
    /// A small preview image (JPEG), inline.
    #[serde(default, with = "b64")]
    pub thumb: Vec<u8>,
}

mod opt_b64 {
    use miisiij_proto::b64;
    use serde::{Deserialize, Deserializer, Serializer};
    pub fn serialize<S: Serializer>(v: &Option<Vec<u8>>, s: S) -> Result<S::Ok, S::Error> {
        match v {
            Some(v) => s.serialize_some(&b64::encode(v)),
            None => s.serialize_none(),
        }
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Vec<u8>>, D::Error> {
        match Option::<String>::deserialize(d)? {
            Some(s) => b64::decode(&s).map(Some).map_err(serde::de::Error::custom),
            None => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_round_trips_as_json() {
        let c = Content {
            v: CONTENT_VERSION,
            id: "ab".into(),
            ts: 5,
            body: Body::Call { call_id: "c".into(), action: CallAction::Ring, video: true, key: Some(vec![1, 2, 3]), key_index: 0 },
        };
        let json = serde_json::to_string(&c).unwrap();
        let back: Content = serde_json::from_str(&json).unwrap();
        assert!(matches!(back.body, Body::Call { key: Some(ref k), .. } if k == &vec![1, 2, 3]));
        let s = Content { v: 1, id: "x".into(), ts: 1, body: Body::Sync(SyncMsg::Read { conv_id: "c".into(), up_to_ts: 9 }) };
        let back: Content = serde_json::from_str(&serde_json::to_string(&s).unwrap()).unwrap();
        assert!(matches!(back.body, Body::Sync(SyncMsg::Read { up_to_ts: 9, .. })));
    }
}
