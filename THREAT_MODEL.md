# Miisiij threat model

Miisiij aims for the kind of privacy Signal gives. It has not been reviewed
by anyone independent, so it does not claim to have reached it. This file
says who Miisiij defends against, how, and where it does not.

## What is being protected

1. What people say: message text, attachments, voice messages, reactions,
   edits, group names, read state.
2. What people say and show on calls: audio, video, shared screens.
3. Who a message really came from, and that it was not changed.
4. Keys: the account identity key, device keys, conversation keys, call keys.

## Who is assumed to be hostile

| Adversary | Can do | Miisiij's answer |
|---|---|---|
| The server and the person who runs it | Read its database and disk, read and alter traffic it relays, lie about users and devices, withhold or reorder messages | End-to-end encryption with MLS; self-certifying user ids; device certificates checked on every device; fail closed |
| The call server (LiveKit SFU) | See and alter every media packet | Media frames are encrypted before they leave the device; the SFU never has the key |
| The network, the hosting company, the reverse proxy | Observe and alter traffic | TLS underneath, and none of them holds any content key either |
| Apple's and Google's push services | See that a device was woken, and when | Pushes carry no content and no names |
| Someone who steals the server's backups | Read everything the server stored | It is all ciphertext, public keys and routing data |
| Someone who steals a device's storage file | Read the file | The local store is encrypted; the key is in the platform keychain |
| A former member of a conversation, or a revoked device | Keep what it already had | Removal starts a new MLS epoch; nothing sent afterwards is readable to it |
| A member of a conversation | Read the conversation (it is a member) | Out of scope: Miisiij cannot stop a recipient from keeping or forwarding what they were sent |

Out of scope entirely: malware on an unlocked device, someone holding an
unlocked device, and the operating system itself.

## How the protections work

**Conversations are MLS groups (RFC 9420).** Miisiij uses the OpenMLS
library, version 0.9, ciphersuite
`MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519`. Every device of every
person in a conversation is a member. MLS gives each message its own key
(forward secrecy), and every membership change produces fresh group secrets
(post-compromise security from that point). Handshake messages are sent
encrypted as well, so the server cannot read proposals or commits.

**Identity does not depend on the server.** A user id is a hash of the
account's public identity key. A device is trusted only if it carries a
certificate signed by that key. Every device checks every certificate itself,
on joining a conversation and on every later change, and a change that
introduces a device whose certificate does not verify is never applied: the
conversation freezes on that device and says why. The one thing a person
takes on trust at first contact is that a username belongs to the right
person. Invitation links carry the inviter's user id in the part of the link
that browsers never send to a server, and two people can compare a 60-digit
safety number. If a username later points at a different identity, the app
says so before anything is sent.

**Calls.** The caller's device creates a random 256-bit key and sends it
inside the conversation's MLS channel. Each device hands it to LiveKit's
frame encryption, which encrypts every audio and video frame (AES-GCM)
before it is sent. If encryption cannot be turned on, the call does not
connect. There is no unencrypted mode. The server's part is to issue a room
ticket to devices that are in the conversation.

**Attachments** are encrypted on the device with a fresh key
(XChaCha20-Poly1305, STREAM construction) and the key travels only inside the
encrypted message. The receiving device checks a hash of the ciphertext
before decrypting.

**Replay and duplication.** MLS refuses a message key it has already used.
Above that, each device processes its mailbox strictly in order and ignores
anything at or below the last position it saved.

**Crash safety is part of security here.** The engine saves its state before
any ciphertext leaves the device, so a crash cannot make it encrypt two
different messages under the same key. If local storage fails, the engine
stops rather than carry on with state that is not on disk.

## What the server learns anyway

Usernames and display names; public keys and device certificates; which
devices are in which conversation (not its name, not its content); for each
message the sending device, the conversation, the size rounded up to 128
bytes, and the time; attachment sizes and times, and which account
uploaded each attachment until it expires; that a call is happening in
a conversation and which devices joined it; push tokens; network addresses.
During a call the call server can also read the small health messages the
devices exchange: how long since each device last received audio, and
whether its microphone is on, muted, blocked or silent. They carry no audio
and no text, but they are not encrypted, because LiveKit's frame encryption
covers media and not data messages.
While open sign-up is on, the server also keeps for two days a keyed hash
(HMAC-SHA-256 under a key in its data directory) of the network address of
each person who made an account without an invitation, with a count. The
address is not stored, but whoever holds both the database and that key can
test a guessed address against it.
For a person who turned message backup on, the server also knows that a
backup exists, when it was last replaced and its padded size (item 19).
Miisiij does not hide who talks to whom from its own server. Signal does more
here (sealed sender, private groups); Miisiij does not.

## Known gaps

These are real and are listed so nobody is surprised by them.

1. **No independent review.** Neither the design nor the code has been
   audited. The MLS implementation is OpenMLS's; how Miisiij uses it is
   Miisiij's own and unreviewed.
2. **The web client trusts the server.** A browser runs whatever code the
   server sends. A hostile server could send code that steals keys. The
   installed apps do not have this weakness. The web client says so in its
   privacy screen.
3. **One call key for everyone in a call.** Every participant holds the same
   media key, so a participant working with the call server could forge
   another participant's media within that call. Per-sender keys would fix
   this. The key is replaced when someone leaves, by a remaining participant.
4. **The account identity key lives on every linked device.** Stealing one
   device's keys gives an attacker the identity until the person notices.
   Revoking the device locks it out of conversations but does not replace
   the identity key. There is no identity rotation yet. With message backup
   on, this reaches the backed-up history too: the backup's key is derived
   from the identity key, so whoever holds the identity key and can still
   sign in a device, or controls the server, can read the backup, including
   messages sent after one device was revoked. A revoked device's own
   credentials no longer fetch the file, but its stored identity key is
   enough to sign in a new device. When identity rotation is built, it must
   re-key the backup.
5. **Revocations are relayed by the server.** A hostile server that hides a
   revocation from one of a person's other devices could get the revoked
   device let back in by that device. Devices that saw the revocation never
   accept it again.
6. **Names are not verified.** A display name is whatever its owner typed.
   Only the safety number proves who someone is. The apps mark people as
   verified only after that check.
7. **Post-compromise recovery happens on membership changes and on a
   schedule, not on every message.** After a device's conversation keys are
   stolen, the attacker reads that conversation until the next commit in it.
8. **No deniability.** MLS signs messages. A recipient can prove to others
   what a sender wrote. Signal's protocol is deniable; MLS is not.
9. **Disappearing messages are a courtesy.** They delete from honest apps.
   They cannot stop a recipient from copying.
10. **History returns only if the backup was on.** A person who loses
    every device and uses the recovery kit keeps their identity and gets back
    into conversations. Earlier messages come back only if they had turned
    message backup on, and only as of the last backup. Attachments older
    than the server's 30 days do not come back, because the backup holds
    their descriptions and keys, not the files. Linking a new device while
    an old one still works brings history across either way.
11. **Metadata.** See "What the server learns anyway". Traffic timing and
    size are visible to the network.
12. **Local data is held in memory while the app runs** and is encrypted on
    disk. Someone with the unlocked device has everything.
13. **A family code is a key to the group.** A group invitation link
    carries a random token in the part of the link no server sees. Anyone
    who gets the link can create an account and be let into that group,
    until its uses run out (10 by default) or it expires (7 days). The
    group shows who was added. Treat the code like the group's front-door
    key: show it, do not post it.
14. **The demo account is a person, not a feature.** The server's owner may
    run an automatic account that answers messages. It is an ordinary
    member of its conversations and reads what it is sent. It says so in its
    first message.
15. **Blocking is local.** A blocked person's direct messages and calls are
    dropped on the blocker's devices. The server still delivers them, and in
    a shared group the blocked person still sees what the blocker writes.
16. **Linking codes are powerful.** Approving a linking code gives that
    device the whole account. The apps say to scan only a code shown on your
    own device.
17. **Open sign-up lets strangers in.** When the owner turns it on, anyone
    can make an account without an invitation, up to the account cap and a
    few per network per day. A stranger with an account can start a
    conversation with anyone whose user id they hold, for example from an
    invitation link someone showed them, and use their share of the
    attachment space. Finding someone by username needs a conversation in
    common while open sign-up is on (`MIISIIJ_USER_LOOKUP=shared`, the
    default then), unless the owner sets it back to `anyone`. The caps limit how many such
    accounts there are, not what each one does, and changing networks gets
    around the daily limit. Blocking stays local (item 15). It is off by
    default.
18. **The server can claim an account was deleted.** When the server says
    a person's account no longer exists, the other members' apps remove
    that person from their groups, so a deleted account does not linger.
    A hostile server could use this to have someone removed. It shows in
    the group as a removal, and the person can be added back; the server
    could already keep that person's messages from arriving.
19. **A message backup gives up forward secrecy for what is in it.** MLS
    gives each message its own key and forgets it. A backup is the opposite:
    one file under one long-lived key, derived from the identity key, holding
    the person's message history. Anyone who gets the recovery kit, or the
    identity key from a device, and the stored file can read every message
    in it. The server stores the file and so learns that a backup exists,
    when it was last replaced and its size after padding (rounded up to a
    power of two, at least 64 KiB). It is off unless the person turns it on,
    and turning it off removes the server's copy.

## Failure behaviour

- A message that cannot be decrypted is dropped and counted. Nothing is
  shown in its place.
- A device that cannot be verified is never added, and a conversation that
  would include one stops on the device that noticed.
- A call that cannot be encrypted does not connect.
- A revoked device is refused by the server and signs itself out.
