# Miisiij

Miisiij is a messenger for one family: messages, photos, voice messages and
calls, end-to-end encrypted. A family runs its own small server, which
relays ciphertext it cannot read, and everyone uses the iPhone app or the
web client to talk to it. There are no phone numbers, ads, feeds or
contact uploads; people join by invitation.

<p>
  <img src="docs/screenshots/chats.png" alt="The list of chats on an iPhone" width="240">
  <img src="docs/screenshots/family-chat.png" alt="A family group conversation" width="240">
  <img src="docs/screenshots/chat-with-video-tile.png" alt="A conversation with a video call shrunk to a floating tile" width="240">
</p>

The people and the photograph in these pictures are invented samples.

## Status

Miisiij is new. Its encryption is the Messaging Layer Security standard
(MLS, RFC 9420), through the OpenMLS library, with call media encrypted
frame by frame inside LiveKit; nothing cryptographic is invented here.
**It has had no independent security review**, and it does not claim to be
as safe as Signal. Read THREAT_MODEL.md, including its list of known gaps,
before trusting it with anything that matters.

The server, the engine and the web client have automated tests that run a
real server, including tests in which the server lies or the network fails;
calls were measured on simulated bad networks in a lab. Nothing has been
tested on a physical iPhone's microphone, with push wake-ups, between two
countries, or on a self-hosted server with a public domain name. The
details and dates are in TEST_RESULTS.md. The iPhone app is on the App
Store in the United States, South Korea and the Philippines:
https://apps.apple.com/us/app/miisiij/id6845294234

## Host your own family server

You need a Linux machine with a public address, a domain name pointing at
it, Docker with Compose, and ports 80 and 443 (TCP), 7881 (TCP) and 7882
(UDP) open. Then, from this repository:

```
cp deploy/miisiij.env.example deploy/.env     # set MIISIIJ_PUBLIC_HOST to your domain
docker compose -f deploy/docker-compose.yml up -d --build
```

The example settings open a one-account door: the first person to open
`https://<your domain>/` can choose "Start a new family" and make an
account, with keys made in their own browser, and then the server shuts
that door by itself. Be that first person. Alternatively, start without the
door and make an invitation on the server with
`docker compose -f deploy/docker-compose.yml exec miisiij miisiij-server invite`.
From your account, "Show the family code" lets relatives join: in a browser
on any computer or Android phone, or in the iPhone app by scanning the code
or pasting the link.

Two limits on iPhone, stated plainly. The App Store app cannot start a new
family on your server, so people on iPhone join your server through an
invitation from it. And a closed iPhone app is not woken by your server for
calls or messages, because only the app publisher's Apple push key can do
that and no relay for other servers exists yet; on a self-hosted server,
calls ring on an iPhone only while the app is open. The web client and an
open app work fully.

DEPLOYMENT.md has the whole guide: the first account, the settings,
backups, upgrades, and a way to try everything on one computer first.

## What is in this repository

```
crates/proto      the wire format and the identity checks shared by everything
crates/core       the client engine: MLS sessions, messaging, attachments, call
                  signalling, device linking, recovery, the encrypted local store
crates/server     the relay server (Rust, SQLite)
crates/ffi        the engine for Swift and Kotlin (UniFFI)
crates/wasm       the engine for browsers (WebAssembly)
crates/demo       an optional account that answers messages, for trying the app alone
clients/ios       the iPhone app (SwiftUI), with the Audio Lab
clients/web       the web client; also the desktop app's contents
clients/desktop   the desktop shell (Tauri)
deploy/           the container's start script and proxy, Compose files, backup and restore
tests/netem       isolated bad-network call tests
tests/live        checks to run against a deployed server
docs/             ENGINE_API.md, the one interface every client uses
```

One Rust engine runs on every platform, so the iPhone app, the web client
and the desktop app cannot disagree about the protocol or the encryption.

## Build and test

The Rust parts need a current stable Rust toolchain. From the repository
root:

```
cargo test -p miisiij-server            # the relay server
cargo test -p miisiij-core              # the engine, end to end against a real server
cargo test -p miisiij-demo              # the demo account
cargo test -p miisiij-core --release --test perf -- --ignored --nocapture   # message timings
```

One engine test also needs the `age` and `sqlite3` programs.

The web client needs Node.js 22 and the engine built for browsers:

```
scripts/build-web-core.sh               # Rust to WebAssembly, into clients/web/src/core/pkg
cd clients/web
npm ci
npx vitest run                          # unit tests
npm run build                           # the files the server serves
```

The browser tests (`npx playwright test` in `clients/web`) run against that
build and need a local server and LiveKit started first with
`clients/web/scripts/local-servers.sh`; run them one file at a time.

The iPhone app needs a Mac with Xcode and XcodeGen. Build the engine with
`scripts/build-ios-core.sh`, then run `xcodegen generate` in `clients/ios`
and open the project. To sign it yourself, change `DEVELOPMENT_TEAM` and
`bundleIdPrefix` in `clients/ios/project.yml` to your own. The desktop
shell builds with `npm run build` in `clients/desktop`.

To run a server and LiveKit on your own computer for development, without
Docker, use `scripts/dev-up.sh` (it needs `livekit-server` installed). It
prints an invitation code; open `http://127.0.0.1:7480/i/<code>` in two
browser profiles to be two people.

## Documents

| File | What it answers |
|---|---|
| THREAT_MODEL.md | Who Miisiij defends against, how, and the known gaps |
| SECURITY.md | Which libraries do the cryptography, and how to report a problem |
| PRIVACY.md | What is kept where and who can see it, in plain words |
| PROTOCOL.md | The contract between clients and server |
| DEPLOYMENT.md | How to host your own server |
| TEST_RESULTS.md | What was tested and measured, with numbers and dates |
| AUDIO_ROUTING_REPORT.md | What iOS allows for microphones and outputs, and a hardware checklist |
| DESIGN.md | The look and the voice |
| docs/ENGINE_API.md | Every engine method and event |

## Reporting a security problem

Please write to carl@themildlyusefulcompany.com rather than opening a public
issue. SECURITY.md says what is in scope and what to include. There is no
bug bounty.

## Licence

Copyright (C) 2026 Carl Kho

Miisiij is free software: you can redistribute it and modify it under the
terms of the GNU Affero General Public License, version 3 only, as
published by the Free Software Foundation (SPDX: `AGPL-3.0-only`). It comes
with no warranty. The full text is in LICENSE. If you run a modified
version as a service for others, the licence asks you to offer them its
source code.
