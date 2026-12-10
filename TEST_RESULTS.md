# Test results

Run on 2026-12-09 on an Apple M5 Max MacBook Pro (macOS 26.5). Most of what
is here ran on one machine: those numbers show what the software itself
costs and whether it behaves correctly, not what the internet adds. The
section "On the project's public server" is the exception.

While these ran, the machine was also building two apps, so the tail
figures are pessimistic.

## Summary

| Suite | Tests | Result |
|---|---|---|
| Relay server (`cargo test -p miisiij-server`) | 49 | all pass |
| Engine unit tests | 10 | all pass |
| Engine end-to-end, against the real server over real HTTP | 27 | all pass |
| Demo account, as the real program against a real server | 1 | passes |
| Backup and restore drill | 1 | passes |
| iPhone app unit and integration tests | 153 | all pass, on the source of build 1.0.0 (3) |
| iPhone simulator in calls with the web client | 3 calls, both directions | connected; audio and video received and decrypted on the iPhone; sending from the iPhone not testable in a simulator |
| Web client unit tests (`npx vitest run`) | 58 | all pass |
| Web client end-to-end tests in real Chromium | 22 | all pass on the flat interface, one file at a time; two network-drop tests timed out on their first run and passed when rerun |
| Bad-network call lab | 13 scenarios | see "Calls on bad networks" |

## What the end-to-end tests prove

Each test starts a real server in the test process and drives two to five
real engines through the same `call(method, json)` door the apps use. A
transport wrapper can lose requests, lose responses, go offline, or let a
test play a lying server.

| Requirement | Test | What it does |
|---|---|---|
| Two invited people exchange encrypted messages | `two_invited_users_exchange_encrypted_messages_with_receipts` | Invitation, lookup, direct conversation, text both ways, delivery and read receipts |
| The server cannot read content | `the_server_never_holds_plaintext` | Sends marked text, a group title, a file, a file name and a reaction, then reads every byte the server stored (database, write-ahead log, blobs) and finds none of the markers. Also checks a client's own store file |
| Offline delivery, in order, exactly once | `messages_sent_while_offline_arrive_in_order_exactly_once` | 60 messages while the recipient is offline |
| No duplicate when the answer is lost, no loss when the request is lost | `a_lost_response_does_not_duplicate_and_a_lost_request_does_not_lose` | |
| Writing with no network | `sending_while_offline_queues_and_delivers_later` | Includes killing and reopening the app while offline |
| Crash after processing, before acknowledging | `a_crash_between_processing_and_acknowledging_does_not_duplicate` | |
| Storage failure | `a_crash_before_saving_loses_nothing` | Nothing is acknowledged before it is saved; the engine stops rather than continue |
| Client and server restarts | `everything_survives_client_and_server_restarts` | |
| Replay and forgery | `replayed_and_forged_envelopes_are_ignored` | The same envelope again, the same ciphertext as a "new" message, and garbage |
| Edit, delete, react, typing, local search | `edits_deletes_reactions_typing_and_search` | Search makes no network request; typing is never stored |
| Disappearing messages | `disappearing_messages_are_deleted_on_every_device` | Deleted from storage too |
| Encrypted attachments | `attachments_are_encrypted_and_tampering_is_detected` | A 300 KB file; a server that flips one bit is caught |
| Group membership and key rotation | `group_membership_changes_rotate_keys_and_lock_out_removed_members` | Add, remove, leave; a removed person reads nothing sent after |
| Two people changing a group at once | `concurrent_changes_to_one_group_both_land` | Both changes land and everyone ends in the same epoch |
| Linked devices, history, revocation | `a_linked_device_gets_everything_and_a_revoked_one_gets_nothing` | Link by code, history and verified marks arrive, read state syncs, revocation rotates keys and signs the device out |
| Identity substitution | `a_lying_server_cannot_swap_identities_or_devices` | Three attacks by the server: a username pointed at someone else, a swapped identity key, a foreign device and key package slipped into a device list |
| Safety numbers | `safety_numbers_match_and_verification_syncs` | |
| Recovery | `an_account_can_be_recovered_with_the_kit_and_old_devices_revoked` | The server's half is useless without the kit; a wrong kit opens nothing |
| Call signalling and keys | `calls_ring_through_the_encrypted_channel_and_share_one_media_key` | Both sides hold the same key, land in the same room; key rotation mid-call; the key is nowhere on the server's disk; a late ring is a missed call; an outsider gets no room ticket |
| Scheduled key refresh | `devices_refresh_their_keys_on_a_schedule` | |
| Endurance of the message path | `a_thousand_messages_both_ways_none_lost_none_doubled` | 1,000 messages with injected losses and a restart of both apps half way; zero undecryptable |
| A live message during an unconfirmed change | `a_live_message_is_not_lost_while_our_own_change_is_unsettled` | Reproduces a race found during development; verified to fail without the fix |
| Leaving, and work surviving a crash | `leaving_is_confirmed_and_a_crash_does_not_lose_a_revocation` | Leaving offline changes nothing and says so; a retry after a lost answer shows the others one departure; a revocation notice read just before a crash is still acted on after restart |
| Only departures travel as proposals | `a_member_cannot_slip_an_addition_in_through_a_proposal` | |
| Family invitation link | `a_family_invitation_link_lets_a_new_person_straight_into_the_group` | One link: new people register and land in the group; an existing account can use it too; it stops after its number of uses; a made-up token does nothing; the token is nowhere on the server's disk |
| A group that starts with one person | `a_family_group_can_start_with_one_person_and_grow_by_its_code` | |
| Blocking | `blocking_someone_drops_their_messages_and_calls_and_syncs_to_my_devices` | Direct messages and calls from a blocked person never show and nothing tells them; in a shared group they stay visible but cannot ring; the block reaches a linked device; unblocking restores the conversation |

The server's own 49 tests cover the same ground from its side: every
authenticated route refuses a missing, wrong and revoked token; certificate
checks; key-package rules; idempotent retries; the epoch check for every
kind of message; racing commits (exactly one wins); gap-free mailboxes;
WebSocket delivery; attachment limits; one-time link data; durability across
a restart; and a privacy test that its logs never contain payloads, tokens or
usernames. Its author broke the code on purpose three ways to confirm the
tests fail when they should.

## On the project's public server

`tests/live/call.mjs`, 2026-12-09, against `https://miisiij.carl.selfhost.imbue.com`
(a rented server in the western United States; the test machine was on a
home connection 20 ms away by ping). Two headless browsers on that machine
signed up through the real invitation flow, so both ends share one internet
connection: this measures one home connection to the server and back, not
two people in two countries.

| What | n | median | p95 | worst |
|---|---|---|---|---|
| Message: Enter pressed to visible on the other screen | 40 | 127 ms | 245 ms | 620 ms |
| Call: Accept pressed to both sides hearing each other | 5 | 0.86 s | | 1.59 s |

All five video calls were end-to-end encrypted on both sides (microphone and
camera tracks), and all ran over UDP on port 7882, which confirms the media
port mapping on that server. First sign-up took 2.5 s; an invited person was
signed up and connected to the inviter 2.3 s after opening the link. Both
test accounts were deleted through the app's own Delete account screen and
the server's totals returned to zero.

Against the targets: message delivery under 150 ms is met at the median and
missed at the 95th percentile; call audio under one second is met at the
median and missed in the worst case. Neither has been measured from Korea or
the Philippines.

`tests/live/demo.mjs`: a browser joined from the demo account's invitation
link, was greeted, got its answer 1.3 s after sending, and deleted its
account.

## Message performance

`cargo test -p miisiij-core --release --test perf -- --ignored --nocapture`,
500 messages, sender and receiver on the same machine, the receiver
connected by a real WebSocket, the server writing durably to disk
(`synchronous=FULL` plus macOS `F_FULLFSYNC`).

| What | n | median | p95 | p99 | worst |
|---|---|---|---|---|---|
| Message appears on the sender's own screen | 500 | 0.36 ms | 0.71 ms | 1.48 ms | 4.00 ms |
| Server has durably accepted it | 500 | 6.05 ms | 9.12 ms | 11.05 ms | 17.49 ms |
| Decrypted and saved on the other device | 500 | 6.13 ms | 9.12 ms | 11.18 ms | 17.38 ms |
| Send to an 8-person group | 200 | 6.54 ms | 10.85 ms | 16.74 ms | 25.16 ms |

Creating an 8-person group took 56 ms. One device catching up on 200 queued
messages took 124 ms. 500 messages were acknowledged with 72 receipt
requests, because receipts are batched.

**Against the target** (local-region online delivery under 150 ms): the
software's share is about 6 ms. A real network adds one round trip to the
server for the sender and the push to the receiver. From the test machine
to the project's server that is tens of milliseconds, so the target is expected to
hold in the US; from Korea or the Philippines the Pacific crossing alone is
130 to 200 ms of round trip, so it will not. This will be measured after
deployment.

A finding from this measurement, now fixed: the first version sent a
delivery receipt inside the receive path, so a burst of incoming messages
queued behind network round trips (p95 was 737 ms on loopback, and would
have been seconds across the Pacific). Showing a message no longer waits on
the network at all.

## Backup and restore drill

`backup_then_restore_onto_a_fresh_server`: a live server with three messages
still queued for an offline device and one attachment is backed up while
running (0.8 s, encrypted with `age`, 329 KB); the server is stopped; the
backup is restored into an empty directory (0.09 s) and a new server is
started on it at a different address. The offline device then receives the
three messages, opens the attachment, and both people keep talking with the
same identities. The backup file contains no readable database header,
username or file name. A wrong key opens nothing. Restoring over existing
data is refused.

## Automated second-pass code review

This was not an independent review and not a security audit. The engine's
four core files were put through an automated second-pass code review, with
the engine's safety rules as the brief. It reported five issues; four were
real and are fixed, each with a test: a proposal from another member could
have been committed by this device without the certificate checks that
incoming commits get; follow-up work after a device change was held only in memory and could be lost in a
crash; a failed "leave" was silently dropped; and one error path cleared a
pending change before knowing it had been applied. The fifth (missing tests)
was because the tests were not in what it was shown. Miisiij has still had
no independent security review.

## Dependency audit

`cargo audit` on 2026-12-09, after upgrading SQLite to the patched version:

| Advisory | Crate | Reachable here? |
|---|---|---|
| RUSTSEC-2026-0459 (SQLite CVE) | libsqlite3-sys 0.30 | **Fixed**: upgraded to rusqlite 0.43 |
| RUSTSEC-2026-0331, -0330 (panic on short hybrid keys) | libcrux-kem 0.0.9 | No. Listed in the lock file through OpenMLS's optional post-quantum ciphersuites, which are not enabled; `cargo tree` shows it is not compiled into any Miisiij binary |
| RUSTSEC-2026-0620 (AVX-512 arithmetic bug) | curve25519-dalek 4.1.3 | No. The AVX-512 backend is only built with a nightly compiler; clients are ARM and WebAssembly. Still worth leaving once OpenMLS's provider moves to version 5 |
| RUSTSEC-2026-0387 (timing variability) | crypto-bigint 0.5.5 | Limited. Reached through P-256, which Miisiij's ciphersuite does not use; the server uses P-256 only to sign its own Apple push token. No fixed version is compatible with the current P-256 crate |
| unmaintained: basic-toml, proc-macro-error2 | build-time only (binding generator) | Not in any shipped binary |

## Clients

**Web client** (`clients/web`), against the real server and a real LiveKit
on the same Mac, two or three real Chromium browsers:

- 51 unit tests and 22 end-to-end tests pass. One of them, the 5-second
  network drop, timed out once in about ten runs; the cause was not found.
- Messaging: joining through a real invitation link; messages both ways;
  history and identity survive a reload; a message sent offline arrives
  exactly once after reconnecting; a photo opens full size and a file
  downloads byte-identical; edit, delete for everyone, reactions; only one
  tab owns the store; the installed app opens offline and queues a message;
  a second linked device sends and receives, and revoking it signs it out.
- Calls: both sides receive audio (packet counts and audio energy rising)
  with encryption on for every track; a participant holding a valid room
  ticket but the wrong key received 210 to 230 packets per stream and
  decoded no audio at all; video with screen share; a three-person call
  where someone leaving replaces the key and the other two still hear each
  other; a real 5-second network drop and recovery without hanging up; a
  ringing device is connected but neither sends nor plays anything.
- Network drops in these tests are made by freezing the browser's network
  process, because Chrome's own "offline" switch does not stop call media.
- Family code: one person starts a group alone; a new person and a signed-in
  person both join from the link and talk there. Block, unblock and report.
- Same-machine timings (best cases): send to shown on the other device,
  median 31 ms, 95th percentile 64 ms, worst 116 ms over 200 messages;
  Accept to first audio packet, median 293 ms (779 ms before the callee
  connected ahead of the answer), worst 398 ms over 20 calls.

**iPhone app** (`clients/ios`), on the flat clay interface that became
build 1.0.0 (3): 153 unit and integration tests pass against a local
server. Run by hand in the simulator on that source, from fresh installs
with two simulated iPhones: sign-up from a pasted invitation link, sign-up
from an opened link, "Invite someone", starting a family group and joining
it with the family code, block, report and unblock, and deleting the
account (the server then answers 404 for that username). All passed.
Scanning a code cannot run in a simulator, which has no camera.

**iPhone app in a call with the web client** (`tests/live/ios-web-call.mjs`,
2026-12-09 evening): one iPhone simulator and one headless Chromium with
synthetic camera and microphone, both on a local server.

| Call | Result on the iPhone |
|---|---|
| Web calls, iPhone answers, voice | Connected; 1,464 audio packets from the web received and decrypted, none failed; timer running |
| iPhone calls, web answers, voice | Web active about one second after Accept; 1,054 packets received and decrypted, none failed |
| Web calls, iPhone answers, video | 130 video frames decoded and shown full screen, plus 1,213 audio packets |

The web side saw the iPhone as a member with encrypted tracks, parsed its
health messages and said, correctly, that the other person's microphone was
blocked. End on either side ended the call on both. The call kept running
as the floating tile and came back from it. Two limits: the simulator's
microphone is revoked, so **nothing here shows an iPhone sending its own
voice or picture**, and the test page had to bypass its security policy
because a local LiveKit is not served over TLS (production is).

The same test found that only the device that presses End writes the call
into the conversation. That is an engine fault, being fixed.

Nothing has run on a physical iPhone: no microphone, no real audio route,
no push delivery.

## Calls on bad networks

`tests/netem`: three Linux containers on a private network inside a virtual
machine on the same Mac. One is the real deployment container (relay,
LiveKit 1.13, Caddy, the web client). Two hold headless Chromium browsers
with synthetic camera and microphone. The two people sign up through the
real invitation flow and make an encrypted video call; `tc netem` and
`iptables` then degrade Bob's link. "Audio made up" is the share of audio a
side heard that its decoder had to invent because packets were late or lost
(steady part of the call; a few percent is inaudible, above about 10% speech
gets hard to follow).

### First run, before any tuning (2026-12-09)

| Scenario (Alice has a clean link; the impairment is on Bob's) | Call stayed connected | Accept to both hearing | Audio made up, Bob / Alice (%) | Bob's round trip | Bob video in (kbit/s) | Longest gap in audio | Bob's route |
|---|---|---|---|---|---|---|---|
| No impairment | yes | 0.8 s | 0.18 / 0 | 1 ms | 671.3 | 0.6 s | udp |
| San Francisco to Seoul: Bob 70 ms each way, 10 ms jitter, 0.3% loss | yes | 2.1 s | 0.23 / 0.27 | 139 ms | 1007.9 | 0.3 s | udp |
| San Francisco to Cebu on mobile data: Bob 100 ms each way, 30 ms jitter, 1.5% loss, 1 Mbit up, 2 Mbit down | yes | 2.9 s | 1.69 / 1.22 | 270 ms | 337.8 | 1.7 s | udp |
| Bob loses 10% of packets both ways | yes | 0.6 s | 1.98 / 0.41 | 0 ms | 757.9 | 0.6 s | udp |
| Bob's link drops packets in bursts (about 7% overall, five in a row on average) | yes | 1.6 s | 2.28 / 0.79 | 0 ms | 405.6 | 0.4 s | udp |
| Bob has 250 kbit/s each way | yes | 1.9 s | 55.46 / 3.94 | 7069 ms | 195.9 | 0.8 s | udp |
| Bob can send only 150 kbit/s but receives freely | yes | 2.2 s | 0 / 13.26 | 2329 ms | 714.7 | 0.4 s | udp |
| Bob 300 ms each way with 80 ms jitter | yes | 6.5 s | 0.31 / 0.58 | 586 ms | 629.2 | 0.4 s | udp |
| Bob's network disappears for 3 seconds mid-call | yes | 0.5 s | 8.74 / 8.74 | 0 ms | 743.3 | 3.5 s | udp |
| Bob's network disappears for 12 seconds mid-call | yes | 0.7 s | 22.31 / 22.43 | 0 ms | 720.3 | 12.0 s | udp |
| Bob's network blocks UDP entirely (hotel or office firewall) | yes | 0.6 s | 0 / 0 | 0 ms | 766.7 | 0.3 s | tcp |
| UDP stops working for Bob mid-call | yes | 0.6 s | 38.34 / 37.58 | 0 ms | 690.5 | 16.4 s | tcp |
| Bob's device gets a new address mid-call (Wi-Fi to mobile data) | yes | 0.6 s | 29.92 / 29.77 | 0 ms | 711.3 | 12.8 s | udp |

What this run showed:

1. **No call dropped.** Not in a 12-second outage, not behind a firewall
   that blocks UDP (the call runs over TCP on port 7881), not when UDP died
   mid-call, not when Bob's device changed address mid-call. In each case the
   app said what was happening ("The connection dropped. Miisiij is
   reconnecting and the call stays open.", "Bob can't hear you right now.").
2. **Simulated Seoul and Cebu links are fine for voice**: under 2% of audio
   made up, including with 1.5% loss and 30 ms of jitter on a 1 Mbit uplink.
   So is 10% random loss (2%) and bursty loss (2.3%).
3. **After a 3-second outage, audio was back about half a second after the
   link returned.** Target: under three seconds. Met.
4. **Failure: a 250 kbit/s link.** The call stayed up, but video kept taking
   the link, Bob's round trip grew to 7 seconds and more than half of what he
   heard was made up. With only his uplink limited to 150 kbit/s, Alice lost
   13% of his voice. This breaks the rule that video must give way before
   voice does. A voice-protection controller is being added to both clients;
   the lab now fails a scenario when voice is not protected.
5. **Slow: answering on long links.** 0.6 to 0.8 s with no impairment
   (target: under one second, met), but 2.1 s on the Seoul link, 2.9 s on the
   Cebu link and 6.5 s at a 600 ms round trip, because connecting takes
   several round trips after Accept is pressed. The engine now lets a ringing
   device connect ahead of the answer (`call.prepare`); the clients are
   adopting it.
6. **Slow: recovery when the path itself changes.** 12.8 s without audio
   after an address change and 16 s after UDP died mid-call. Being worked on.

### After the fixes in the web client (2026-12-09 evening)

The web client gained a voice-protection controller (it steps video down,
then off, when queueing delay rises above the call's own baseline), connects
a ringing device ahead of the answer, and forces an immediate reconnection
when it detects that its own path has died. These numbers come from runs
of the same lab made while the changes were being written. The complete 13-scenario run
on the final build has NOT been repeated yet, because the Mac was busy
building the iPhone app and a loaded machine distorts the lab;
`tests/netem/results/latest.md` holds only the last three scenarios run.

| Scenario | Before | After |
|---|---|---|
| Bob has 250 kbit/s each way: audio made up for Bob, round trip | 55%, 7.1 s | 0%, 105 ms |
| Same link with a deep queue | not measured | 2.7%, 72 ms |
| Bob can send only 150 kbit/s: audio made up for Alice, round trip | 13%, 2.3 s | 0% both sides, 90 ms (measured one build before the last tweak) |
| Bob 300 ms each way with 80 ms jitter | 0.3% | 0.1%, video still flowing at 217 kbit/s |
| UDP stops working mid-call: longest gap in audio | 16.4 s | 3.1 to 5.3 s |
| Device gets a new address mid-call: longest gap in audio | 12.8 s | 3.1 to 3.4 s |
| Answer time, no impairment | 0.6 to 0.8 s | 0.7 s |
| Answer time, Seoul link | 1.7 to 2.1 s | 1.75 s |
| Answer time, Cebu link | 2.7 to 2.9 s | 2.6 s |
| Answer time, 600 ms round trip | 5.8 to 6.5 s | 5.7 to 6.5 s |

What changed and what did not:

1. **Voice is now protected on a thin link.** The failure in point 4 above
   is fixed in the web client: video gives way and voice stays clean.
2. **Recovery after a path change is three to five seconds**, down from 13
   to 16. The target of three seconds is met for an address change and not
   always met when UDP dies.
3. **Answer time on long links did not improve in the lab.** The lab presses
   Accept the instant the call rings, so connecting ahead of the answer has
   nothing to gain there. When a person takes a moment to answer, the saving
   is real (779 ms to 293 ms on one machine). Answering on a 600 ms round
   trip still takes about six seconds.
4. The reconnection trick uses a LiveKit call the library marks internal. It
   is isolated in one function and does nothing if a later version removes
   it.
5. Redundant audio (RED) stays off: LiveKit's browser library turns it off
   whenever frame encryption is on, and encryption is not optional here.

"Device-switch recovery under 500 ms" and "eight-hour endurance" were not
measured: the first needs physical audio hardware, the second was not run.

## Not tested

- Anything from outside the United States, or between two different
  networks.
- Any physical audio hardware: AirPods, RØDE microphones, USB-C headphones,
  the Beo Grace case. The checklist is in AUDIO_ROUTING_REPORT.md.
- Push notifications reaching a closed app.
- An eight-hour call.
- A call between a real iPhone and another device.
