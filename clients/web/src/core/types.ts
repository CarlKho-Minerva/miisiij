// Shapes the engine returns. See docs/ENGINE_API.md.

export interface Account {
  user_id: string;
  username: string;
  display_name: string;
  device_id: string;
  device_name: string;
  server: string;
  read_receipts: boolean;
}

export interface Attachment {
  blob_id: string;
  key: string;
  sha256: string;
  size: number;
  mime: string;
  name: string;
  width?: number;
  height?: number;
  duration_ms?: number;
  voice?: boolean;
  waveform?: string;
  thumb?: string;
}

export type MsgState = "sending" | "sent" | "failed" | "received";

export interface Message {
  id: string;
  conv_id: string;
  kind: "text" | "system";
  sender: string;
  sender_name: string;
  subject_name?: string;
  mine: boolean;
  ts: number;
  text: string;
  reply_to: string | null;
  attachments: Attachment[];
  reactions: Record<string, string[]>;
  edited: boolean;
  deleted: boolean;
  state: MsgState;
  delivered_to: string[];
  read_by: string[];
  expire_secs: number;
  expires_at: number | null;
  system: string | null;
  read: boolean;
}

export interface Member {
  user_id: string;
  name: string;
  me: boolean;
}

export interface Conversation {
  id: string;
  kind: "direct" | "group";
  title: string;
  peer: string | null;
  peer_verified: boolean;
  members: Member[];
  last: Message | null;
  last_ts: number;
  unread: number;
  muted: boolean;
  disappear_secs: number;
  left: boolean;
  blocked: string | null;
  /** The other person in a direct conversation is blocked by me. */
  peer_blocked?: boolean;
  /** Came back from the message backup; read-only (and `left`) until the
   *  people in it let this device back in. */
  restored?: boolean;
}

export interface Contact {
  user_id: string;
  username: string;
  display_name: string;
  verified: boolean;
  blocked?: boolean;
  first_seen: number;
}

export interface LookupResult {
  user_id: string;
  username: string;
  display_name: string;
  identity_changed: boolean;
  verified: boolean;
  devices: number;
}

export interface Device {
  device_id: string;
  name: string;
  created_at: number;
  current: boolean;
}

export type CallPhase = "ringing" | "outgoing" | "active" | "ended";

export interface CallView {
  call_id: string;
  conv_id: string;
  video: boolean;
  key: string;
  key_index: number;
  from_user: string;
  started_ts: number;
  phase: CallPhase;
  ended: null | "declined" | "missed" | "hangup" | "elsewhere";
  joined: boolean;
  url?: string;
  token?: string;
  room?: string;
  identity?: string;
}

export interface ServerInfo {
  name: string;
  protocol: number;
  version: string;
  max_blob_bytes: number;
  calls_enabled: boolean;
  push: { apns: boolean; fcm: boolean };
  open_signup?: boolean;
  /** Largest message backup the server keeps; 0 or absent: it keeps none. */
  max_archive_bytes?: number;
}

/** `archive.status` and `archive.set_enabled`. */
export interface ArchiveStatus {
  enabled: boolean;
  /** Unix ms of the last successful backup, or null. */
  last_success: number | null;
  /** Bytes this device last stored on the server. */
  size: number;
  /** The engine's sentence from the last failed attempt, or null. */
  last_error: string | null;
  due: boolean;
  notice: string;
}

/** `archive.backup_now`. */
export interface BackupResult {
  uploaded: boolean;
  message: string;
  size: number;
  conversations: number;
  messages: number;
}

/** `archive.restore`. */
export interface ArchiveRestoreResult {
  found: boolean;
  conversations: number;
  messages: number;
  already_present: number;
}

export interface InviteInfo {
  valid: boolean;
  inviter?: { user_id: string; username: string; display_name: string };
}

export interface DiagInfo {
  engine: string;
  protocol: number;
  conversations: number;
  messages: number;
  outbox: number;
  pending_commits: number;
  undecryptable: number;
  last_seq: number;
  acked_seq: number;
}

export type EngineEvent =
  | { t: "conv_updated"; conv_id: string }
  | { t: "conv_removed"; conv_id: string }
  | { t: "msg_added"; conv_id: string; id: string }
  | { t: "msg_updated"; conv_id: string; id: string }
  | { t: "msg_removed"; conv_id: string; id: string }
  | { t: "typing"; conv_id: string; user_id: string; on: boolean }
  | { t: "call_incoming"; call: CallView }
  | { t: "call_updated"; call: CallView }
  | { t: "identity_changed"; username: string; old_user_id: string; new_user_id: string }
  | { t: "security_notice"; conv_id: string; code: string; detail: string }
  | { t: "contact_updated"; user_id: string }
  | { t: "devices_changed"; user_id: string }
  | { t: "signed_out" }
  | { t: "storage_failed"; message: string }
  | { t: "undecryptable"; conv_id: string };

export interface EngineError {
  code: string;
  message: string;
}

/** The state of this device's link to the server, as the worker sees it. */
export type LinkState = "starting" | "connecting" | "online" | "offline" | "signed_out";

export interface ConnectionStatus {
  state: LinkState;
  /** Unix ms of the next reconnect attempt while offline, if one is planned. */
  retryAt: number | null;
  /** Number of reconnects since the page opened. */
  reconnects: number;
}
