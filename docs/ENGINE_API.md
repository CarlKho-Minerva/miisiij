# Engine API

Every Miisiij client embeds the same Rust engine (`crates/core`) and talks to
it through one function:

```
call(method: string, args_json: string) -> string
```

The answer is always JSON text, one of:

```json
{"ok": <result>, "events": [ ... ], "pending": false}
{"err": {"code": "network", "message": "..."}, "events": [ ... ], "pending": true}
```

`events` is everything that happened since the last call, including things
caused by this call. A host dispatches them after every call.

`pending` is true when something is waiting on the network: a message to
send, a receipt, a missed envelope to fetch, a change to finish.

### Two lanes

Showing something must never wait on the network, so the engine splits its
methods in two and a host gives each kind its own serial queue (the engine
is safe to call from both at once):

- **Instant methods** only touch local state and return in about a
  millisecond: every read (`account.get`, `conv.list`, `conv.get`,
  `conv.devices`, `msg.list`, `msg.get`, `msg.search`, `contacts.*`,
  `security.safety_number`, `call.get`, `call.list`, `diag.info`, `sync.ws`,
  `archive.status`, `archive.due`),
  `sync.push`, and the writes that queue work: `msg.send`, `msg.edit`,
  `msg.delete`, `msg.react`, `conv.mark_read`, `conv.set_muted`,
  `conv.set_disappearing`, `conv.rename`, `security.set_verified`,
  `security.accept_identity_change`, `contacts.block`, `account.set_read_receipts`,
  `devices.rename`, `link.cancel`. `msg.send` adds the message in state
  `sending` and returns; it has not been sent yet.
- **Network methods** talk to the server and can take as long as the network
  takes: everything else, including `sync.flush`, `sync.run`, `sync.tick`,
  `conv.create_*`, `conv.add_members`, `call.*`, `link.start`, `link.poll`,
  `link.approve`, `users.lookup`, `devices.list`, `archive.set_enabled`,
  `archive.backup_now`, `archive.restore`.

**The rule:** whenever any answer has `pending: true`, call `sync.flush` on
the network lane, once, coalescing requests that pile up while one is
running. If the answer to `sync.flush` itself still says `pending: true`
(the network is down), do not loop: the 5-second `sync.tick` retries.

A browser has one worker thread, so there both lanes are the same thread;
keep the synchronous HTTP timeout at 15 seconds so a dead network cannot
hold the engine for long.

Two more functions move file bytes without base64:

```
attachmentUpload(data: bytes, meta_json: string) -> string   // {"ok": Attachment} | {"err": ...}
attachmentDownload(attachment_json: string) -> bytes          // throws on failure
```

Bindings: Swift and Kotlin through UniFFI (`crates/ffi`, class
`MiisiijEngine`, constructor `open(storePath, storageKey)`); JavaScript
through wasm-bindgen (`crates/wasm`, class `MiisiijEngine`, constructor
`new MiisiijEngine(host, storageKey)`, see that crate's doc comment for the
`host` object).

## Error codes

| `code` | Meaning | What a host should do |
|---|---|---|
| `network` | The server could not be reached, or no answer came back | Show "waiting for network"; retry later with `sync.tick`. Queued messages are kept |
| `unauthorized` | This device was revoked or the account deleted | A `signed_out` event also fires. Show the signed-out screen |
| `untrusted` | A certificate, device or identity failed verification | Show a security warning. Never retry silently |
| `state` | The request does not make sense right now (unknown conversation, already left, no account) | Show the message |
| `bad_input` | An argument is missing or invalid | Fix the call |
| `crypto` | Something could not be decrypted or verified | Show the message |
| `storage` | The local store failed. The engine refuses further work | Tell the person to restart the app |
| `signup_closed` | Registering without an invitation, and this server is not taking new families (open sign-up is off) | Show the message: "This server is not taking new families right now. Ask someone who uses it for an invitation." Offer the invitation path |
| `signup_full` | Registering without an invitation, and the server has reached its account cap | Show the message: "This server is full and is not taking new families. Ask someone who uses it for an invitation." |
| `signup_limited` | Registering without an invitation, and this network made too many accounts today | Show the message: "Too many new accounts were made from this network today. Try again tomorrow, or ask someone who uses this server for an invitation." Do not retry by itself |
| `account_storage_full` | Uploading an attachment, and this account's own allowance on the server is used up | Show the message: "Your attachment storage on this server is full. Attachments are removed 30 days after they are sent, which makes room again." |
| `archive_needs_kit` | `archive.set_enabled {on: true}` before the account has a recovery kit | Show the message: "Make a recovery kit first, so a new phone can open your backup." Offer the recovery kit screen |
| `archive_off` | `archive.backup_now` while backups are off on this device | Show the message: "Backups are turned off on this device." |
| `archive_unavailable` | This server keeps no message backups (an older server, or its owner turned them off) | Show the message: "This server does not keep message backups. Ask the person who runs it to turn them on." |
| `archive_too_large` | The message history is larger than this server's cap even after compression | Show the message, which names the cap, for example: "Your messages are too large to back up on this server, which keeps backups of up to 67.1 MB. Ask the person who runs it to raise the limit." |
| `archive_newer` | `archive.restore` found a backup made by a newer version of the app | Show the message: "This backup was made by a newer version of Miisiij. Update the app, then restore again." |
| `epoch_conflict`, `not_member`, `not_found`, `invite_invalid`, `username_taken`, `rate_limited`, `too_large`, `storage_full`, ... | The server's own error codes, passed through | Show the message |

For the four sign-up and storage codes and the five `archive_*` codes above,
the engine's `message` is exactly the sentence shown, written by the engine
itself, so a host can show it as it is. For every other code `message` is
unchanged.

## The host's loop

1. Open the engine. Call `account.get`. If it returns `null`, show onboarding.
2. Otherwise call `sync.ws` and open a WebSocket to `url`. Native: send the
   header `Authorization: Bearer <token>`. Browser: append `?token=<token>`.
3. Pass every text frame to `sync.push {frame}` on the instant lane and show
   what its events say. Then follow the rule above: if `pending`, schedule
   `sync.flush`. (On connect the server sends a `hello` frame, which makes
   the engine catch up on the next flush.)
4. Call `sync.tick` on the network lane every 5 seconds while the app is in
   the foreground, and once whenever the network comes back or the app
   returns to the foreground. It retries queued sends, deletes expired
   messages, refreshes keys and tops up key packages.
5. If the socket drops, reconnect with backoff (1 s, 2 s, 4 s, up to 30 s).
6. On a push notification wake-up, call `sync.run`.

## Methods

Arguments marked `?` are optional. All ids are opaque strings.

### Account

| Method | Arguments | Result |
|---|---|---|
| `account.get` | | `null` or `{user_id, username, display_name, device_id, device_name, server, read_receipts}` |
| `server.info` | `server` | `{name, protocol, version, max_blob_bytes, calls_enabled, push: {apns, fcm}, open_signup}`. Network. `open_signup` is true only while this server lets a person start without an invitation; an older server leaves it out, which reads as false |
| `invite.info` | `server, code` | `{valid, inviter?: {user_id, username, display_name}}` |
| `account.register` | `server, invite?, username, display_name, device_name` | `null`. Network. An empty or missing `invite` asks to start without an invitation |
| `account.set_profile` | `display_name` | `null` |
| `account.set_read_receipts` | `on` | `null` |
| `account.sign_out` | | `null`. Wipes this device. To also free the server slot, revoke the device from another one |
| `account.delete` | | `null`. Leaves every group first (the others see `member_left`), then deletes the account on the server and wipes this device. A leave that cannot be delivered does not stop the deletion; the other members' apps then remove the person when they learn the account is gone, and that shows as `member_removed` by whoever did it. If the deletion fails, nothing is wiped; groups already left stay left |
| `invite.create` | `max_uses?, days?, conv_id?` | `{code, url}`. Network. The URL's `#fragment` is never sent to the server. Without `conv_id` it is the inviter's user id and the link is good for one person. With `conv_id` (a group) it is `<inviter id>.<token>`, good for 10 people by default, and whoever opens it is also let into that group |
| `invite.join` | `inviter, token?` | `{conv_id}` of the direct conversation with the inviter. Network. With a `token` it also asks to be let into the group the link was for; that happens as soon as one of the inviter's devices is online, and the group then arrives as a `conv_updated` event |

`server` may be `host`, `host:port` or a full `https://` URL.

**Starting without an invitation.** Before offering "start a new family"
on onboarding, call `server.info {server}` and show the option only when
`open_signup` is true. Then call `account.register` with no `invite` (or
`""`). The new account is like any other: the person can start a group
alone (`conv.create_group` with no `user_ids`), make its family code with
`invite.create {conv_id}`, and the family joins with that code as before.
If the door shut in between, registration fails with `signup_closed`,
`signup_full` or `signup_limited`; show the message and offer the
invitation path. Nothing is kept on the device after a refusal.

An invitation link looks like `https://<server>/i/<code>#<inviter_user_id>`,
or `https://<server>/i/<code>#<inviter_user_id>.<token>` for a group (the
"family QR code"). On opening one, a client calls `invite.info`, shows who
invited, registers, then calls `invite.join {inviter, token}` with the two
parts of the fragment, so the people are connected at once, using the user
id from the link rather than anything the server says. A person who already
has an account and opens such a link skips registration and calls
`invite.join` directly. While the group has not arrived yet, say so: "You
will be added to the family as soon as Nico's phone is online."

To show a family QR code: `invite.create {conv_id}` from the group's info
screen, then draw `url` as a QR code and offer the share sheet.

### Devices

| Method | Arguments | Result |
|---|---|---|
| `link.start` | `server, device_name` | `{payload}`. On the NEW device. Show `payload` as a QR code and as copyable text |
| `link.poll` | | `{done}`. On the new device, every 2 seconds until `done` is true |
| `link.cancel` | | `null` |
| `link.approve` | `payload` | `{device_id}`. On an EXISTING device, after scanning. Then call `sync.run` a few times over the next seconds; the engine adds the new device to every conversation and sends it history |
| `devices.list` | | `[{device_id, name, created_at, current}]` (`created_at` in unix seconds) |
| `devices.rename` | `name` | `null` |
| `devices.revoke` | `device_id` | `null`. Removes another device everywhere and rotates keys |
| `recovery.create` | | `{kit}`. Show once; the person must save it. It replaces any earlier kit |
| `recovery.restore` | `server, kit, device_name, revoke_others?` | `null`. On a fresh device. Restores the identity; conversations return as contacts' apps come online. Earlier messages come back only if the person had message backups on: call `archive.restore` next |

### People

| Method | Arguments | Result |
|---|---|---|
| `users.lookup` | `username` | `{user_id, username, display_name, identity_changed, verified, devices}` (`devices` is how many devices the person has). If `identity_changed` is true, show a warning and do not start a conversation until the person confirms. On a server with `MIISIIJ_USER_LOOKUP=shared` (the default while open sign-up is on) it finds only people this account already shares a conversation with; anyone else, and a name that does not exist, both fail with `not_found`. Say "No one by that name that you know here" rather than "that name does not exist" |
| `security.accept_identity_change` | `username, user_id` | `null` |
| `contacts.list` | | `[{user_id, username, display_name, verified, blocked, first_seen}]` |
| `contacts.block` | `user_id, blocked` | `null`. Instant; synced to the account's other devices. A blocked person's direct messages and calls are dropped when they arrive, the conversation with them leaves `conv.list`, and they are not told. In a shared group they stay visible but cannot ring this device. Sending to them is refused until they are unblocked |
| `contacts.get` | `user_id` | same shape or `null` |
| `security.safety_number` | `user_id` | `{digits}`: twelve groups of five digits, identical on both people's devices |
| `security.set_verified` | `user_id, verified` | `null`. Synced to the account's other devices |

### Conversations

A conversation view:

```json
{"id": "...", "kind": "direct" | "group", "title": "Mira",
 "peer": "u...", "peer_verified": false,
 "members": [{"user_id": "u...", "name": "Mira", "me": false}],
 "last": <message view or null>, "last_ts": 1765300000000, "unread": 2,
 "muted": false, "disappear_secs": 0, "left": false, "blocked": null,
 "restored": false}
```

`blocked` is a sentence when the conversation is frozen because a device in
it could not be verified. Show it; sending is refused.

`restored` is true for a conversation that came back from the message
archive and that the people in it have not let this device back into yet.
`left` is true as well, so sending is refused. Show its history with a line
such as "You'll be back in this conversation when someone in it opens
Miisiij." Both turn false when they let the device in. The other people's
apps let a device back in only when the person has no working device left
in the conversation, so a person who lost every device should choose to
sign out the others when recovering; a lost device that still counts as
live keeps the new one out.

| Method | Arguments | Result |
|---|---|---|
| `conv.list` | `include_blocked?` | conversation views, newest first. Direct conversations with blocked people are left out unless `include_blocked` is true (for a "Blocked people" settings screen). Each view has `peer_blocked` |
| `conv.get` | `conv_id` | one view or `null` |
| `conv.devices` | `conv_id` | `{epoch, devices: [{user_id, device_id, name}]}` |
| `conv.create_direct` | `user_id` | `{conv_id}` (the existing one if there is one) |
| `conv.create_group` | `title, user_ids` | `{conv_id}` |
| `conv.add_members` | `conv_id, user_ids` | `null` |
| `conv.remove_members` | `conv_id, user_ids` | `null` |
| `conv.leave` | `conv_id, delete_history?` | `null` |
| `conv.rename` | `conv_id, title` | `null` |
| `conv.set_disappearing` | `conv_id, secs` | `null`. 0 turns it off |
| `conv.set_muted` | `conv_id, muted` | `null` |
| `conv.mark_read` | `conv_id` | `null`. Call when the conversation is on screen and a message arrives or it is opened |
| `conv.typing` | `conv_id, on` | `null`. At most every 4 seconds while typing; send `on: false` when the field empties or the message is sent |

### Messages

A message view:

```json
{"id": "...", "conv_id": "...", "kind": "text" | "system",
 "sender": "u...", "sender_name": "Mira", "mine": false,
 "ts": 1765300000000, "text": "kumusta",
 "reply_to": null, "attachments": [Attachment],
 "reactions": {"u...": ["👍"]}, "edited": false, "deleted": false,
 "state": "sending" | "sent" | "failed" | "received",
 "delivered_to": ["u..."], "read_by": ["u..."],
 "expire_secs": 0, "expires_at": null, "system": null, "read": true}
```

For `kind: "system"`, `system` is a tag, `sender` the user who did it and
`text` the user it was done to (`subject_name` is that user's name):
`member_added`, `member_removed`, `member_left`, `removed` (you were
removed), `device_added`, `device_removed`, `timer_changed` (`text` is the
new number of seconds), `call_missed`, `call_missed_video`, `call_ended`,
`call_ended_video`, `call_unanswered`, `call_unanswered_video`, `call_failed`,
`call_failed_video` (accepted but media never connected) (for call
tags `text` is the duration in milliseconds). Hosts turn tags into sentences.
Every device that was in a call gets one record when it ends, whoever
pressed End. Only the device that pressed End knows whether media ever
flowed, so `call_failed` appears there alone; the other side records
`call_ended`. A device that rang but did not answer, because the person
answered on another device, records nothing.

An attachment:

```json
{"blob_id": "...", "key": "<b64>", "sha256": "<b64>", "size": 12345,
 "mime": "image/jpeg", "name": "beach.jpg", "width": 4032, "height": 3024,
 "duration_ms": 0, "voice": false, "waveform": "<b64>", "thumb": "<b64 jpeg>"}
```

| Method | Arguments | Result |
|---|---|---|
| `msg.list` | `conv_id, before_ts?, limit?` | `{messages, more}`, oldest first, the `limit` (default 60) newest before `before_ts` |
| `msg.get` | `conv_id, id` | message view or `null` |
| `msg.send` | `conv_id, text?, reply_to?, attachments?` | `{id}`. Instant: the message exists locally in state `sending` and `pending` is true. It becomes `sent` (a `msg_updated` event) when a flush delivers it |
| `msg.edit` | `conv_id, id, text` | `null` (own messages only) |
| `msg.delete` | `conv_id, id, for_everyone?` | `null` |
| `msg.react` | `conv_id, id, emoji, remove?` | `null` |
| `msg.search` | `query, limit?` | message views. Runs only on this device |
| `blob.upload` | `data (b64), mime?, name?, width?, height?, duration_ms?, voice?, waveform?, thumb?` | Attachment. For small files; prefer `attachmentUpload` |
| `blob.download` | `attachment` | `{data (b64)}`. Prefer `attachmentDownload` |

To send a photo: make a small JPEG thumbnail (longest side 320 px, under
24 KiB), call `attachmentUpload(bytes, {mime, name, width, height, thumb})`,
then `msg.send {conv_id, text, attachments: [result.ok]}`. A voice message is
an attachment with `voice: true`, `duration_ms` and a `waveform` of up to 64
bytes (one loudness value per bar).

### Message archive

An opt-in, end-to-end encrypted backup of this account's message history on
its own server, so a person who loses every device gets earlier messages
back after `recovery.restore`. It is off by default. The switch is synced to
the account's other devices; any of them may upload, and the last upload
wins. Hosts decide when to back up; the engine only answers whether one is
due.

When the person turns it on, show this sentence, which is also `notice` in
`archive.status`:

"Miisiij keeps an encrypted copy of your messages on your family's server.
Your devices and your recovery kit can open it. Anyone who gets your
recovery kit could read it too."

| Method | Arguments | Result |
|---|---|---|
| `archive.status` | | `{enabled, last_success, size, last_error, due, notice}`. Instant. `last_success` is unix ms or `null`; `size` is the bytes this device last stored; `last_error` is the sentence from the last failed attempt or `null` |
| `archive.due` | | `{due}`. Instant. True when backups are on and the last success is more than 20 hours old, or there has been none |
| `archive.set_enabled` | `on` | the same object as `archive.status`. Network. On: refused with `archive_needs_kit` until the account has a recovery kit, and with `archive_unavailable` on a server that keeps no backups. Off: backups stop on this device at once and the server copy is removed; if the network is down the answer is a `network` error with `pending: true`, and the removal finishes on a later flush |
| `archive.backup_now` | | `{uploaded, message, size, conversations, messages}`. Network. Builds, compresses, pads, encrypts and uploads. When nothing changed and the server still holds this device's last upload, it uploads nothing: `uploaded` is false and `message` is "Nothing has changed since the last backup." That still counts as a success for `archive.due` |
| `archive.restore` | | `{found, conversations, messages, already_present}`. Network. Downloads this account's backup, opens it, and merges it by message id: nothing is duplicated and what is already here keeps its order. `found` is false when there is none. Calling it twice adds nothing the second time. A backup that is damaged, altered, cut short or from another account fails with `crypto` and imports nothing. After a restore, backups are on for this device |

Examples:

```json
call("archive.set_enabled", "{\"on\": true}")
{"ok": {"enabled": true, "last_success": null, "size": 0, "last_error": null, "due": true,
        "notice": "Miisiij keeps an encrypted copy of your messages on your family's server. Your devices and your recovery kit can open it. Anyone who gets your recovery kit could read it too."},
 "events": [], "pending": false}

call("archive.backup_now", "{}")
{"ok": {"uploaded": true, "message": "Backed up.", "size": 65571, "conversations": 2, "messages": 4},
 "events": [], "pending": false}

call("archive.restore", "{}")
{"ok": {"found": true, "conversations": 2, "messages": 4, "already_present": 0},
 "events": [{"t": "conv_updated", "conv_id": "..."}], "pending": true}
```

What a host does:

1. Settings: a switch "Back up my messages". When it is turned on, call
   `archive.set_enabled {on: true}` and show the sentence above. On
   `archive_needs_kit`, show its message, offer the recovery kit screen,
   then try again. Read `archive.status` to draw the switch, the time of
   the last backup and any `last_error`.
2. Whenever the app comes to the foreground, and from a background task
   about once a day, call `archive.due` on the instant lane. Only when it
   is true, call `archive.backup_now` on the network lane, preferably on
   Wi-Fi and power. Never call it in a loop: a failure is recorded in
   `last_error`, and the next due check tries again.
3. After `recovery.restore` succeeds on a new device, call `archive.restore`
   once, then follow the usual rule on `pending`. Show the counts, for
   example "Restored 120 messages in 3 conversations". When `found` is
   false, tell the person there was no backup.
4. A restored conversation has `restored: true` until the people in it let
   this device back in; see the conversation view.
5. Turning the switch off calls `archive.set_enabled {on: false}`. A
   `network` error there means the copy on the server is removed when the
   network is back; tell the person that.

The backup does not hold attachment files. Their descriptors come back, but
an attachment older than 30 days is gone from the server and cannot be
opened after a restore. Messages set to disappear and messages deleted for
everyone are never in a backup.

### Sync

| Method | Arguments | Result |
|---|---|---|
| `sync.ws` | | `{url, token}` |
| `sync.push` | `frame` | `null`. Instant: decrypts, saves, reports events |
| `sync.flush` | | `null`. Sends and fetches whatever is pending |
| `sync.run` | | `{received}`. Fetches the mailbox now, then flushes |
| `sync.tick` | | `null`. Flush plus periodic housekeeping |
| `push.register` | `platform, environment?, apns_token?, apns_voip_token?, fcm_token?, bundle_id?` | `null` |
| `diag.info` | | counts only: `{engine, protocol, conversations, messages, outbox, pending_commits, undecryptable, last_seq, acked_seq}` |

### Calls

A call view:

```json
{"call_id": "...", "conv_id": "...", "video": true,
 "key": "<b64, 32 bytes>", "key_index": 0, "from_user": "u...",
 "started_ts": 1765300000000,
 "phase": "ringing" | "outgoing" | "active" | "ended",
 "ended": null | "declined" | "missed" | "hangup" | "elsewhere",
 "joined": true,
 "url": "wss://...", "token": "...", "room": "...", "identity": "u...:d..."}
```

`url`, `token`, `room` and `identity` are present only in the results of
`call.start` and `call.accept`.

| Method | Arguments | Result |
|---|---|---|
| `call.start` | `conv_id, video?` | call view with connection details |
| `call.prepare` | `call_id` | call view with connection details, for a call that is still ringing. Sends nothing to anyone. Use it to connect to LiveKit ahead of the answer |
| `call.accept` | `call_id, prepared?` | call view with connection details. With `prepared: true` (after `call.prepare`) it is an instant method, returns no connection details, and the answer goes out on the next flush |
| `call.end` | `call_id, connected?` | `null`. Declines a ringing call or hangs up. Pass `connected: false` when media never flowed, so the log says the call failed instead of giving a duration |
| `call.rotate_key` | `call_id` | call view with the new `key` and `key_index` |
| `call.get` | `call_id` | call view or `null` |
| `call.list` | | calls that are not ended |

Answering fast: connecting to LiveKit takes several network round trips,
which is 2 to 3 seconds on a link to Asia. So when `call_incoming` arrives, a
host calls `call.prepare`, connects to the room with encryption set up but
publishes NOTHING and plays nothing, and waits. When the person presses
Accept it calls `call.accept {prepared: true}`, publishes the microphone and
starts playing. If the person declines, or the call ends, it disconnects. A
device must never publish audio or video before the person has accepted.

How a host runs a call:

1. `call.start` or `call.accept` gives `url`, `token` and `key`.
2. Connect to LiveKit at `url` with `token`, with end-to-end encryption
   REQUIRED: a shared-key provider given the `key` field exactly as the
   engine returns it, as a STRING (the base64url text, not the decoded
   bytes), at index `key_index`, with the SDK's default salt and
   derivation. Every client does it the same way, which is what makes an
   iPhone and a browser derive the same media key. If the SDK cannot enable encryption, do not
   connect; show an error. Never fall back to an unencrypted call.
3. On a `call_updated` event with a higher `key_index`, set the new key at
   that index on the key provider.
4. On `call_updated` with `phase: "ended"`, disconnect. When the local person
   hangs up, disconnect and call `call.end`.
5. When a participant leaves a group call, the participant with the lowest
   `identity` still in the room calls `call.rotate_key`.

The key never goes to the server or to LiveKit. LiveKit participants are
named `{user_id}:{device_id}`; show a participant as a member only if its
`user_id` is in the conversation, and show media only when its frames
decrypt.

## Events

Each event is an object with a `t` field.

| `t` | Fields | Meaning |
|---|---|---|
| `conv_updated` | `conv_id` | Re-read with `conv.get` |
| `conv_removed` | `conv_id` | |
| `msg_added` | `conv_id, id` | Re-read with `msg.get` |
| `msg_updated` | `conv_id, id` | State, receipts, reactions, edit or deletion changed |
| `msg_removed` | `conv_id, id` | Deleted locally or expired |
| `typing` | `conv_id, user_id, on` | Clear after 8 seconds without a refresh |
| `call_incoming` | `call` | Ring. Report to CallKit / the system call UI |
| `call_updated` | `call` | Phase, key or outcome changed |
| `identity_changed` | `username, old_user_id, new_user_id` | A username now points at a different identity |
| `security_notice` | `conv_id, code, detail` | `device_added`: a person in the conversation has a new device. `untrusted`: something failed verification and was refused |
| `contact_updated` | `user_id` | |
| `devices_changed` | `user_id` | |
| `signed_out` | | This device was revoked or the account deleted |
| `storage_failed` | `message` | The engine has stopped; restart the app |
| `undecryptable` | `conv_id` | A message could not be decrypted and was dropped. Nothing is shown |
