# Security

## Status

Miisiij is new, has had no independent security review, and makes no claim
of being production-ready or equivalent to Signal. Signal-level privacy is
the goal the design is measured against. THREAT_MODEL.md lists what is
protected, how, and the known gaps.

## Reporting a problem

Write to carl@themildlyusefulcompany.com with "Miisiij security" in the
subject. Please do not open a public issue for a problem that could hurt
people using Miisiij before it is fixed.

Include what you found, how to reproduce it (the commit or release, the
client, and the steps), and what an attacker gains. A proof of concept
helps; please test only against a server you run yourself, never against
someone else's.

One person maintains Miisiij, so there is no promised response time.

There is no bug bounty and no payment for reports.

**In scope:** the code in this repository. That means the engine
(`crates/core`, `crates/proto`), its bindings (`crates/ffi`, `crates/wasm`),
the server (`crates/server`), the iPhone, web and desktop clients, and the
container setup in `deploy/` and `Dockerfile`. Of particular interest:
anything that lets the server, the network or an outsider read content,
impersonate a person or device, add a device or member to a conversation,
replay or forge a message, decrypt a call, or learn more than
THREAT_MODEL.md says the server learns.

**Out of scope:** the known gaps already listed in THREAT_MODEL.md (unless
you find they are worse than described); problems in the libraries listed
below, which should go to their own maintainers (tell us too if Miisiij's
use of them makes it worse); the security of a particular person's server
and its hosting; denial of service by sheer traffic; and attacks that need
an unlocked device or malware on it.

## What is reused, and what is ours

Nothing cryptographic is invented here.

| Job | What does it | Licence |
|---|---|---|
| Group messaging encryption (MLS, RFC 9420) | OpenMLS 0.9.2 with its RustCrypto provider | MIT |
| Signatures for identities and certificates | ed25519-dalek 2 (Ed25519) | BSD-3-Clause |
| Attachment and local-store encryption | chacha20poly1305 0.10 (XChaCha20-Poly1305; STREAM for files) | MIT or Apache-2.0 |
| Device-link sealing | HPKE (RFC 9180) through OpenMLS's provider: X25519, HKDF-SHA256, ChaCha20-Poly1305 | MIT |
| Key derivation, hashing | hkdf, sha2 | MIT or Apache-2.0 |
| Compression of the message backup before it is encrypted | flate2 1.1 with its pure-Rust backend, miniz_oxide 0.9 (raw DEFLATE) | MIT or Apache-2.0; miniz_oxide also Zlib |
| Call media transport and frame encryption | LiveKit server 1.13 and its client SDKs (WebRTC, AES-GCM frame encryption) | Apache-2.0 |
| TLS for the engine's own requests | rustls through ureq | MIT, Apache-2.0, ISC |

Ours: the application protocol around these (PROTOCOL.md), which is how
accounts, device certificates, invitations, delivery, linking, recovery and
the message backup fit together. That composition is the part most in need of review.

Signal's own library (libsignal) was considered and not used. It is
AGPL-licensed, Signal does not support third-party use of it, and it has no
supported browser build. MLS was chosen because it is an IETF standard with
a maintained Rust implementation that runs on every target platform, handles
groups and multiple devices natively, and gives forward secrecy and
post-compromise security.

## Properties and where they come from

| Property | Mechanism | Tested by |
|---|---|---|
| Only members can read | MLS private messages | `the_server_never_holds_plaintext`, `group_membership_changes_rotate_keys_and_lock_out_removed_members` |
| Forward secrecy | MLS per-message keys; past epoch secrets kept for at most 2 epochs | by construction (OpenMLS) |
| Post-compromise security | A new MLS epoch on every membership or device change, and each device refreshes its own keys in every conversation weekly | `devices_refresh_their_keys_on_a_schedule` |
| Per-device identities, multi-device | One MLS leaf per device, each with an identity-signed certificate | `a_linked_device_gets_everything_and_a_revoked_one_gets_nothing` |
| The server cannot swap an identity or slip in a device | Self-certifying user ids; certificates and key packages checked on the device | `a_lying_server_cannot_swap_identities_or_devices`, server-side `certificate_checks` |
| Nothing unchecked rides into a commit | The only proposal a client stores is a member removing itself; additions arrive only in commits, which are checked leaf by leaf | `a_member_cannot_slip_an_addition_in_through_a_proposal` |
| Identity-change warning | A username that now maps to another identity is flagged before use; a person's new device is announced in the conversation | same test; `a_linked_device...` |
| Safety numbers | Iterated SHA-512 over both identity keys, 60 digits | `safety_numbers_match_and_verification_syncs` |
| Device revocation | Identity-signed revocation; removal commit in every conversation | `a_linked_device...` |
| Encrypted attachments | XChaCha20-Poly1305 STREAM, random key per file, hash checked before decryption | `attachments_are_encrypted_and_tampering_is_detected`, `blob::tests` |
| Encrypted calls, key never on the server | Random call key inside MLS; LiveKit frame encryption; no unencrypted mode | `calls_ring_through_the_encrypted_channel_and_share_one_media_key`; media-level checks in the client test suites |
| Replay protection | MLS generation tracking; in-order mailbox with a saved position | `replayed_and_forged_envelopes_are_ignored` |
| No duplicate or lost message when the network fails | Idempotency keys; state saved before sending; unknown-outcome commits kept until settled | `a_lost_response_does_not_duplicate...`, `a_thousand_messages_both_ways...` |
| Local data unreadable on disk | Encrypted append-only store | `store::tests`, second half of `the_server_never_holds_plaintext` |
| Recovery under the person's control | Identity key sealed under a random key that exists only in the kit | `an_account_can_be_recovered_with_the_kit_and_old_devices_revoked` |

## Fail-closed rules

1. No plaintext path exists: there is no setting, fallback or error branch
   that sends a message, attachment or media frame unencrypted.
2. A device whose certificate does not verify is never added to a
   conversation, and a commit that would add one is not applied.
3. A call does not connect unless frame encryption is confirmed on.
4. If the local store cannot be written, the engine stops.

## Operating the server safely

- The admin dashboard and metrics need the admin token generated on first
  start and kept in the data directory. They show totals only.
- Only these are exposed: 443 (web, API, call signalling), 7881/tcp and
  7882/udp (call media). The database is a local file, never a network
  service.
- Secrets are generated on the server and never printed. Backups made with
  `deploy/backup.sh` are encrypted with `age`.
- Anyone who publishes a build of the apps in an app store has to answer
  that store's export-compliance questions: Miisiij uses encryption.

## Dependency checks

Run `cargo audit` and `cargo deny check licenses` at the repository root and
`npm audit` in `clients/web`. The latest results are in TEST_RESULTS.md.
