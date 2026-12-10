# Miisiij protocol, version 1

This is the contract between the Miisiij clients and the Miisiij server. The
Rust types live in `crates/proto/src/lib.rs`; when this file and the types
disagree, the types win and this file gets fixed.

There are two layers and they are separate on purpose.

1. **The cryptographic protocol** is MLS (RFC 9420) as implemented by OpenMLS
   0.9, ciphersuite `MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`.
   Miisiij does not define any cryptography of its own. Every conversation is
   one MLS group whose members are *devices*.
2. **The application protocol** is ours: how accounts, devices, invitations,
   delivery, attachments and calls work around those MLS groups. It is
   versioned by `PROTOCOL_VERSION` (currently 1), sent by clients in the
   `X-Miisiij-Protocol` header.

The server is a delivery service. It is treated as untrusted for content: it
stores and forwards opaque MLS ciphertext and encrypted blobs. It never
receives message plaintext, attachment keys, identity private keys or call
keys. What it necessarily does see is listed under "What the server knows".

## Identities

- **Account identity key (AIK).** One Ed25519 key pair per account, created on
  the first device. It moves to a new device only inside an end-to-end
  encrypted link transfer or a user-held recovery key.
- **User id.** `u` + lowercase base32 (no padding) of the first 16 bytes of
  `SHA-256(signing_input("miisiij/user-id/v1", [aik_pub]))`. The id is
  self-certifying: nobody, including the server, can put a different identity
  key behind an existing user id.
- **Device.** Each device has its own Ed25519 MLS signature key and a random
  `device_id` (`d` + 16 hex bytes). A **device certificate** (`DeviceCert`) is
  the AIK's signature over `(user_id, device_id, aik_pub, sig_pub, created_at)`.
  The certificate is the MLS credential identity of that device's leaf, so
  every group member can check, without the server, that a leaf belongs to the
  user it claims.
- **Username.** A unique lowercase handle (`[a-z0-9_]{3,24}`). The mapping
  username -> user id is the one thing a user has to take from the server on
  first contact. It is protected by invitation links (which carry the
  inviter's user id in the URL fragment, never sent to the server) and by
  safety numbers.
- **Revocation.** `Revocation` is an AIK-signed statement that a device is no
  longer trusted. Clients refuse to add a revoked device to any group.

`signing_input(label, fields)` is `len32(label) || label || (len32(f) || f)*`
with big-endian 32-bit lengths.

## Transport

HTTPS, JSON bodies, base64url without padding for binary fields. All paths
are under `/v1`. Authenticated requests carry `Authorization: Bearer <token>`,
where the token was returned once when the device registered. Errors use the
`ApiError` body with a stable `code`.

| Status | `code` | Meaning |
|---|---|---|
| 400 | `bad_request` | Malformed request |
| 401 | `unauthorized` | Missing, unknown or revoked device token |
| 403 | `not_member` | The device is not a member of that group |
| 403 | `forbidden` | Not allowed for another reason |
| 404 | `not_found` | |
| 409 | `epoch_conflict` | Stale epoch; body carries `current_epoch` |
| 409 | `username_taken`, `device_exists`, `group_exists` | |
| 410 | `invite_invalid` | Unknown, expired or used-up invitation |
| 413 | `too_large` | |
| 429 | `rate_limited` | |
| 403 | `signup_closed` | Registration without an invitation while open sign-up is off, or when the server could not tell where the request came from |
| 403 | `signup_full` | Registration without an invitation when the server holds as many accounts as its owner allows for open sign-up |
| 429 | `signup_limited` | Registration without an invitation when this network address has used its allowance for the day (UTC). Carries `Retry-After` |
| 507 | `storage_full` | The server's total attachment storage is full |
| 507 | `account_storage_full` | This account's own attachment allowance is used up |

The `signup_*` and `account_storage_full` codes were added on 2026-12-09
(constants in `miisiij_proto::codes`). Their `message` is a plain sentence
a client may show as it is.

### Endpoints

Public (no token):

| Method and path | Body -> response | Notes |
|---|---|---|
| `GET /healthz` | -> `ok` | |
| `GET /v1/info` | -> `ServerInfo` | `open_signup` is true only while the owner has turned open sign-up on and the account cap is not reached. `max_archive_bytes` is the largest message archive the server keeps for one account; 0, or an older server that leaves it out, means it keeps none |
| `GET /v1/invites/{code}` | -> `InviteInfo` | Does not consume the code |
| `POST /v1/register` | `RegisterReq` -> `RegisterResp` | Consumes one use of the invitation. Server checks the username, that `cert.user_id` is derived from `cert.aik_pub`, and the AIK signature. An empty `invite` asks for open sign-up; see "Starting without an invitation" |
| `POST /v1/devices` | `AddDeviceReq` -> `RegisterResp` | Adds a device to an existing account. Authenticated by the certificate: valid AIK signature for a known user, `created_at` within 10 minutes, `device_id` never seen before. Sends `Notice::DevicesChanged` to the account's other devices and to every device that shares a group with it |
| `GET /v1/link/{link_id}` | -> `LinkBlob` | One-time fetch; 404 until stored; deleted after the first read and after 10 minutes |
| `GET /v1/backup/{user_id}` | -> raw bytes | Account recovery blob; encrypted under a 256-bit user-held key |

Authenticated:

| Method and path | Body -> response | Notes |
|---|---|---|
| `POST /v1/invites` | `CreateInviteReq` -> `CreateInviteResp` | |
| `GET /v1/users/{user_id}` | -> `UserInfo` | |
| `GET /v1/users/lookup?username=` | -> `UserInfo` | Depends on the server's `MIISIIJ_USER_LOOKUP`. `anyone`: any account finds any username. `shared` (the default while open sign-up is on): found only by the person themselves or by someone who already has a device in a group with one of theirs; anyone else gets 404 `not_found` with the same body as a username that does not exist. Lookup by user id (`GET /v1/users/{user_id}`), invitations and family codes are not affected |
| `PUT /v1/profile` | `UpdateProfileReq` | |
| `GET /v1/devices` | -> `UserInfo` for the caller | |
| `DELETE /v1/devices/{device_id}` | `Revocation` | Caller must be the same user; server verifies the AIK signature, deletes the token, mailbox, key packages and push tokens of that device, removes it from every group's routing set, stores the revocation, and sends `Notice::DevicesChanged` to every device that shared a group with the user |
| `POST /v1/keypackages` | `UploadKeyPackagesReq` -> `KeyPackageCount` | A new last-resort package replaces the old one |
| `GET /v1/keypackages/count` | -> `KeyPackageCount` | |
| `POST /v1/keypackages/claim` | `ClaimKeyPackagesReq` -> `ClaimKeyPackagesResp` | One package per requested device. One-time packages are deleted when claimed; the last-resort package is returned (and kept) when none are left. A device with no package at all is simply absent from the response |
| `PUT /v1/link/{link_id}` | `LinkBlob` | `link_id` is 32 hex chars chosen by the new device |
| `PUT /v1/backup` | raw bytes (max 1 MiB) | Replaces the caller's recovery blob |
| `PUT /v1/archive` | raw bytes (at most `max_archive_bytes`) -> `ArchivePutResp` | Replaces the caller's account archive (see "Message archive"). 413 `too_large` past the cap, 403 `forbidden` when the server keeps no archives, 400 for an empty body. The answer's `version` is a new random tag for each upload |
| `GET /v1/archive` | -> raw bytes | The caller's account archive, or 404 `not_found`. Answered only for a current device of that account: there is no path that names another account, and a revoked device's token is refused with 401 like everywhere else |
| `GET /v1/archive/info` | -> `ArchiveInfo` | Whether an archive is stored for the caller's account, with its `version`, `size` and `updated_at`, and whether a recovery blob is stored (`recovery`) |
| `DELETE /v1/archive?version=` | | Removes the caller's account archive. With `version`, only if that is still the current one, so a device can take back its own upload without removing a newer one. Always 204 |
| `POST /v1/groups` | `CreateGroupReq` | Registers a group at epoch 0 whose only member is the calling device. Idempotent for the same creator |
| `POST /v1/send` | `SendReq` -> `SendResp` | See "Delivery" |
| `GET /v1/mailbox?after=&limit=` | -> `MailboxResp` | Items with `seq > after`, ascending, at most `limit` (default 200, max 500) |
| `POST /v1/mailbox/ack` | `AckReq` | Deletes stored items with `seq <= up_to` |
| `GET /v1/ws` | WebSocket | Token in `Authorization` or `?token=`. Server sends `ServerFrame::Hello`, then `ServerFrame::Env` for every new mailbox item and every ephemeral item. Client may send `ClientFrame::Ping` |
| `POST /v1/blobs` | raw bytes -> `BlobResp` | Encrypted attachment. Size limit `max_blob_bytes`; stored for 30 days. Refused with `account_storage_full` past the account's own allowance, and `storage_full` past the server's total. The server records which account uploaded it until it expires |
| `GET /v1/blobs/{blob_id}` | -> raw bytes | Any registered device may fetch; the id is 128 random bits and the content is useless without the key |
| `POST /v1/calls/join` | `CallJoinReq` -> `CallJoinResp` | Caller must be a member of `group_id`. Mints a LiveKit token for room `SHA-256(group_id || "/" || call_id)` (hex, first 32 chars), identity `{user_id}:{device_id}` |
| `PUT /v1/push` | `PushRegisterReq` | |
| `DELETE /v1/account` | | Deletes the account, every device, mailbox, key package, backup, message archive and push token. Its attachments stay readable for the people they were sent to until they expire, no longer counted against anyone |

### Starting without an invitation

Every account makes its own identity key on the device, so an invitation
is only a door policy. A server may also let people in without one, which
is how a stranger who installs the app can start a family of their own and
then bring the family in with the family code. It is off unless the owner
turns it on (`MIISIIJ_OPEN_SIGNUP=1`, see DEPLOYMENT.md).

`POST /v1/register` with `invite` set to the empty string:

1. Refused with 403 `signup_closed` while open sign-up is off.
2. Refused with 403 `signup_closed` when the server cannot tell the client's
   address (behind a trusted proxy, a missing or unreadable
   `X-Forwarded-For`). The daily limit is never skipped.
3. Refused with 403 `signup_full` when the server already holds
   `MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS` accounts in total. The count and the
   insert happen in one transaction, so two sign-ups cannot both take the
   last place.
4. Refused with 429 `signup_limited` when this address has made
   `MIISIIJ_OPEN_SIGNUP_PER_IP_PER_DAY` accounts today (UTC). An IPv6
   address is counted by its /64 network. Only successful sign-ups count.
5. Otherwise the account is created exactly like an invited one, with no
   inviter.

The client's address is taken, behind the server's own proxies, as the
right-most `X-Forwarded-For` entry (followed by the TCP peer) that is not
loopback, private, link-local or in `MIISIIJ_TRUSTED_PROXIES`. Entries a
client writes itself end up to the left of the one its first proxy adds,
so they cannot move the result.

The daily counter stores, per day, an HMAC-SHA-256 of the day and the
address under a key that the server generates on first start and keeps in
its data directory. Rows are deleted after two days. Registration with a
valid invitation is unchanged and ignores all of the above.

Compatibility: `ServerInfo.open_signup` is new and optional, so an older
client ignores it and a newer client reading an older server sees `false`.
An older server answers an empty invitation with 410 `invite_invalid`, as
it always did.

### Delivery

The server keeps, per group: the current `epoch` and the set of member
`device_id`s. That is routing state only.

`POST /v1/send`:

1. Idempotency comes first: if `(sender_device, msg_id)` was already
   accepted, return the stored `SendResp` and do nothing else, even if the
   device has since been removed or the epoch has moved on. This is what lets
   a client whose response was lost find out that its commit did land.
   Idempotency records are kept at least 7 days.
2. The sender must be in the group's device set, else 403 `not_member`
   (an unknown group answers the same way).
3. `epoch` must equal the group's current epoch, else 409 `epoch_conflict`
   with `current_epoch`. This holds for every kind. A client that gets a 409
   processes its mailbox first and then re-encrypts.
4. `kind = app` or `proposal`: append one `Envelope` to the mailbox of every
   member device except the sender. With `ephemeral = true` nothing is
   stored; the envelope goes only to devices with an open WebSocket and has
   `seq = 0`.
5. `kind = commit`, all in one database transaction: the group epoch becomes
   `epoch + 1`; the commit envelope goes to every device that was a member
   before the commit, except the sender (devices being removed receive it
   too, so they learn they were removed); `commit.remove` devices leave the
   set; `commit.add` devices join the set and each receives its own
   `Kind::Welcome` envelope with `epoch = epoch + 1`.
6. After the transaction commits, envelopes are pushed over open WebSockets,
   and devices without one get a content-free push wake-up according to
   `notify`.

Each device's mailbox `seq` is strictly increasing and gap-free. Clients
process envelopes in `seq` order, persist their own state, then ack. A device
that crashes before acking gets the same items again and skips those at or
below its persisted `seq`. Stored envelopes expire after 30 days.

### What the server knows

Usernames, display names, public identity keys and device certificates; which
devices are in which group (not what the group is called or what is said in
it); for every message its sender device, group, size and time; blob sizes,
upload times and which account uploaded each blob, until it expires; push
tokens; IP addresses at the reverse proxy; for an account that turned the
message archive on, that an archive exists, when it was last replaced and
its padded size. While open sign-up is on, it
keeps for two days a keyed hash of each address that made an account
without an invitation, and how many. It does not
know message content, attachment content or names, reactions, read state,
contact nicknames, group titles, device names, or call keys.

## Application messages

Inside an MLS application message is a JSON object, the *content*, defined in
`crates/core/src/content.rs`. It is versioned by its `v` field. Receipts,
reactions, edits, deletions, typing, call signalling, conversation settings
and account sync between a user's own devices are all content, so all of them
are end-to-end encrypted. MLS pads ciphertext to a multiple of 128 bytes.

## Attachments

The sender encrypts the file with XChaCha20-Poly1305 in the STREAM
construction (64 KiB segments) under a fresh random 256-bit key, uploads the
ciphertext as a blob, and puts `{blob_id, key, sha256, size, mime, name}` in
the message content. Thumbnails and voice-message waveforms travel the same
way, or inline in the content when small.

## Calls

Media runs through a self-hosted LiveKit SFU. Media frames are encrypted end
to end with LiveKit's frame encryption (AES-GCM) under a random 256-bit call
key that the caller generates and sends inside the MLS-encrypted ring
message, so the SFU forwards ciphertext it cannot decrypt. The key is rotated
through the same MLS group when the call's membership changes. The server
only mints room tokens.

## Message archive

A person may turn on a backup of their message history. It is off unless
they turn it on. One device builds a snapshot, encrypts it, and stores it
with `PUT /v1/archive`; a later upload replaces the earlier one, from any of
the account's devices (the last one wins). A device restored with the
recovery kit fetches it with `GET /v1/archive` and merges it in.

**Key.** HKDF-SHA-256 of the account identity key's 32-byte secret, with no
salt and the info string `miisiij/archive-key/v1`. Every device of the
account holds that secret, and a device restored with the recovery kit gets
it from the recovery blob, so all of them derive the same key. The key never
leaves the device. Making a new recovery kit does not change it.

**Layout.** The plaintext is a 28-byte header, the body, then zero bytes:

| Bytes | Field |
|---|---|
| 8 | `MSJARCHV` |
| 1 | major version, currently 1. A reader refuses any other |
| 1 | minor version, currently 0. A reader accepts a higher one |
| 1 | compression: 1 is raw DEFLATE (RFC 1951), 0 is none |
| 1 | 0 |
| 8 | when the snapshot was made, unix milliseconds, big-endian |
| 8 | body length in bytes, big-endian |

The body is JSON: `{"v": 1, "user_id", "convs": [...], "contacts": [...],
"messages": [...]}`. Conversations carry their id, kind, title, member user
ids, creation and last times, and whether the person had left. Contacts
carry user id, username and display name as known on the device. Messages
are text messages in the engine's own form: id, conversation, sender,
times, text with edits applied, reactions, delivery and read receipts,
attachment descriptors and thumbnails. A snapshot never holds MLS group
state, private keys, device tokens, attachment contents, messages set to
disappear, messages deleted for everyone, or messages not yet sent.

**Padding and encryption.** The plaintext is padded with zeros to the next
power of two of at least 64 KiB, and at most the largest size that still
fits `max_archive_bytes` once sealed. It is sealed like an attachment:
XChaCha20-Poly1305 in the STREAM construction with 64 KiB segments and a
fresh random 19-byte nonce prefix for every snapshot. A reader decrypts the
whole file, then checks the header, the body length and that the padding is
all zero. Any failure, including truncation, discards everything and
imports nothing.

**The switch.** Whether backups are on is synced between the account's own
devices as account content in their own conversation (`{"t": "sync", "s":
"archive", "on", "at"}`, where `at` is unix milliseconds): the latest change
wins. A newly linked device gets it with the rest of the account's settings. Turning it off on one
device removes the server copy. A device that learns the switch went off
also takes back its own last upload with `DELETE /v1/archive?version=`,
in case that upload landed after the removal.

**Attachments are not in the archive.** A descriptor holds an attachment's
key, but the encrypted file stays on the server for only 30 days, so a
photo or voice message older than that cannot be opened after a restore.

## Device linking

The new device shows a QR code holding a random `link_id`, its `device_id`,
its signature public key and an ephemeral HPKE public key. An existing device
scans it, signs a device certificate with the AIK, and stores at
`PUT /v1/link/{link_id}` an HPKE-sealed bundle (certificate, AIK private key,
account profile). The new device fetches it, registers with
`POST /v1/devices`, and the existing device then adds it to the account group
and to every conversation.
