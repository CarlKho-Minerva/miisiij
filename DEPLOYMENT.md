# Host your own Miisiij server

Miisiij is meant to be run by a family for itself. One person (the owner
in this guide) runs a small server; everyone else uses the iPhone app or the
web client and never touches it. The server relays ciphertext it cannot
read, so the owner cannot read anyone's messages, but the owner does learn
who talks to whom and when (THREAT_MODEL.md, "What the server learns
anyway").

This guide has been followed on one computer only (on 2026-12-09, with the
trial setup described at the end, "Try it on one computer first"): the
first account through the one-account door, the door shutting, an
invitation made on the server, a relative joining from the family code, a
message between them, and a backup restored into a fresh volume. Nobody
has yet run it on a server with a public address and a real domain name,
so the parts that need one (certificates from a public authority, calls
across the internet, the media ports, and which visitor addresses Docker
passes through) are untested. Please report what you find.

## What you need

- A Linux machine with a public internet address that stays on: a small
  rented server is enough. Two CPU cores and 2 GB of memory are plenty for a
  family; building the image needs more memory than running it, so build on
  a machine with at least 4 GB if the server is smaller (see "Upgrades").
- A domain name, with a DNS record (A, and AAAA if the machine has IPv6)
  pointing at that address, for example `chat.example.org`.
- Docker with the Compose plugin (`docker compose version` answers).
- These ports open to the internet, in the machine's firewall and in any
  firewall of the hosting company: 80/tcp and 443/tcp (web, API, call
  signalling, and the certificate check), 7881/tcp and 7882/udp (call media).
  Nothing else needs to be open.
- A copy of this repository on the machine.

## Layout

One container, three processes, started by `deploy/entrypoint.sh`:

```
internet ── 80, 443 ──> Caddy (TLS) ──┬─ /rtc*  ──> LiveKit signalling (127.0.0.1:7880)
                                      └─ the rest ─> miisiij-server (127.0.0.1:7480)
internet ── 7882/udp, 7881/tcp ─────────> LiveKit media
```

- `miisiij-server` (Rust): accounts, invitations, encrypted mailboxes,
  encrypted attachments, room tickets, and the web client's files. Its
  database is SQLite in the data volume.
- `livekit-server`: the call media relay. It forwards encrypted frames.
- `caddy`: TLS, with a certificate it obtains and renews by itself, and one
  address for the other two.

Secrets (the LiveKit key pair and the admin token) are generated on first
start into `secrets.env` in the data volume and are never printed. No GPU,
no Redis, no message bus, no Kubernetes.

## Start the server

From the repository root on the server:

```
cp deploy/miisiij.env.example deploy/.env
# edit deploy/.env: set MIISIIJ_PUBLIC_HOST to your domain name
docker compose -f deploy/docker-compose.yml up -d --build
```

The first build compiles the Rust server and the web client and takes
several minutes. Compose reads the settings from `deploy/.env` (the
directory of the Compose file), so every later command needs only
`-f deploy/docker-compose.yml`. When it is done:

```
docker compose -f deploy/docker-compose.yml ps        # the miisiij service is running
curl https://chat.example.org/healthz                 # answers ok
```

Caddy asks a public certificate authority for a certificate the first time
someone connects. That works only when the domain points at this machine
and ports 80 and 443 reach it. If `curl` reports a certificate error, read
`docker compose -f deploy/docker-compose.yml logs miisiij` for Caddy's
reason.

## Make the first account, with your own keys

Every account's keys are made on the person's own device, never on the
server. The first account is yours. There are two ways to make it.

**From the web client, with the one-account door (the default in
`deploy/miisiij.env.example`).** The two lines `MIISIIJ_OPEN_SIGNUP=1` and
`MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS=1` let the first person who opens your
server make an account without an invitation, and then the door shuts by
itself, because the server holds one account. So do it straight after the
first start:

1. Open `https://chat.example.org/` in a browser on a computer you trust.
2. Choose "Start a new family", pick a username and your name, and name
   your family. The browser makes your keys and keeps them.
3. Check that the door shut: `https://chat.example.org/v1/info` now shows
   `"open_signup": false`.
4. Set `MIISIIJ_OPEN_SIGNUP=0` in `deploy/.env` (or delete both lines) and
   run the `docker compose ... up -d` command again, so the door stays shut
   even if your account is ever deleted.

If the web client does not offer "Start a new family" to you, or
`/v1/info` already shows `"open_signup": false` before you made your
account, someone else got there first. Stop the server, remove the data volume (`docker compose -f
deploy/docker-compose.yml down -v`, which deletes everything), and start
again.

**From an invitation made on the server.** Delete the two door lines from
`deploy/.env` before the first start, then make a one-time invitation:

```
docker compose -f deploy/docker-compose.yml exec miisiij miisiij-server invite
```

It prints an invitation code. Open `https://chat.example.org/i/<code>` in a
browser and make your account there, or use the code in the iPhone app (see
below). `invite --uses 3 --days 2` makes one that works three times within
two days; the defaults are once, within seven days.

## Bring your family in

Once you have an account, invite people from inside the app, not from the
server:

- "Show the family code" (on the Family screen) shows a code and a link for
  your family group. Someone who scans the code or opens the link makes an
  account on your server and lands in the group. The code works ten times
  within seven days by default; treat it like a front-door key and show it
  rather than post it (THREAT_MODEL.md, gap 13).
- "Invite someone" makes a link for one person and opens a conversation
  with them.

What your relatives do depends on their device:

- **Android, Windows, Mac, Linux:** open the link in a browser. The web
  client is served by your server at `https://chat.example.org/`, and it can
  be installed as an app from the browser. Read the web client's limit in
  THREAT_MODEL.md (gap 2) before relying on it.
- **iPhone:** install Miisiij from the App Store (it is listed in the
  United States, South Korea and the Philippines; elsewhere, build it from
  `clients/ios`), open it, choose "Open the invitation", and then scan the
  family code from another person's screen,
  paste the invitation link, or type the code with your server's address
  under "Advanced". Tapping a link from your server opens it in Safari, in
  the web client, because the App Store app only opens links from its
  publisher's own server.

## Two limits on iPhone with your own server

These are real today and are not hidden anywhere else.

1. **The App Store app cannot start a new family on your server.** Its
   first screen offers "Start a new family" only for its publisher's
   server. On iPhone, people join a server like yours through an invitation
   from it, as above. Make the first account from the web client or from a
   server invitation.
2. **A closed iPhone app is not woken by your server.** When the app is
   closed, only Apple's push service can wake it for a call or a message,
   and Apple accepts those wake-ups only when they are signed with the app
   publisher's push key. Your server does not have that key, and no relay
   that would forward wake-ups for other servers exists yet. So on a
   self-hosted server, an iPhone rings for calls and shows new messages only
   while Miisiij is open (or was in use moments ago). Messages are not lost:
   they wait on the server for up to 30 days and arrive when the app is
   opened. The web client and an open iPhone app work fully.

One more difference: "Block and report" writes the report as an email to
the app publisher's support address, and the `/support` page names that
address too. Reports about people on your server therefore do not reach
you. To change that in your own build, edit `REPORT_ADDRESS` in
`clients/web/src/screens/chat/Person.tsx` and the support text in
`clients/web/scripts/make-static-pages.mjs`.

## Settings

Put any of these in `deploy/.env` and run the `docker compose ... up -d`
command again. Leaving one out means its default.

| Variable | Default | Meaning |
|---|---|---|
| `MIISIIJ_PUBLIC_HOST` | (required) | The domain name of the server |
| `MIISIIJ_OPEN_SIGNUP` | 0 (off) | 1 lets a person make an account without an invitation. Invitations work either way |
| `MIISIIJ_OPEN_SIGNUP_MAX_ACCOUNTS` | 300 | Open sign-up stops when the server holds this many accounts in total. Invitations still work past it. With 1, only the first account can be made this way |
| `MIISIIJ_OPEN_SIGNUP_PER_IP_PER_DAY` | 5 | New accounts without an invitation per network address per day (UTC). An IPv6 address counts by its /64 |
| `MIISIIJ_USER_LOOKUP` | `shared` while open sign-up is on, otherwise `anyone` | Who can find a person by exact username. `anyone`: every account. `shared`: only the person and people who already share a conversation with them; anyone else gets the same answer as for a name that does not exist. Invitations, family codes, linking and recovery work the same either way |
| `MIISIIJ_MAX_BLOB_BYTES` | 52428800 (50 MB) | Largest single attachment |
| `MIISIIJ_BLOB_QUOTA_BYTES` | 3221225472 (3 GB) | Total attachment storage. Attachments expire after 30 days |
| `MIISIIJ_BLOB_QUOTA_PER_USER_BYTES` | 314572800 (300 MB) | The most attachment bytes one account may have stored at a time, so one person cannot fill the shared total. 0 means no per-account limit |
| `MIISIIJ_ARCHIVE_MAX_BYTES` | 67108864 (64 MiB) | The largest message backup one account may store. Each account that turns backup on keeps one encrypted file of up to this size, never expired, separate from the attachment allowance; plan disk space for accounts times this size at worst. 0 means this server keeps no message backups |
| `MIISIIJ_TRUSTED_PROXIES` | empty | Extra address ranges (space separated, for example `100.64.0.0/10`) that count as your own proxies, on top of loopback, private and link-local. Only needed if a proxy of yours sits in front of the container outside those ranges |
| `MIISIIJ_NODE_IP` | discovered by STUN | The public address LiveKit tells devices to send call media to. Set it if the machine cannot reach a public STUN server or has several addresses |

The settings for iPhone wake-ups (`APNS_KEY_PATH`, `APNS_KEY_ID`,
`APNS_TEAM_ID`) only work with the app publisher's Apple key; see the
limits above.

## The admin page

`https://chat.example.org/admin?token=<admin token>` shows totals only:
accounts, devices, waiting messages, storage, how many accounts keep a
message backup and their total size, and whether open sign-up is on.
The token is in the data volume:

```
docker compose -f deploy/docker-compose.yml exec miisiij sh -c '. /data/secrets.env && echo "$MIISIIJ_ADMIN_TOKEN"'
docker compose -f deploy/docker-compose.yml exec miisiij miisiij-server stats
```

## Which address the server sees

Open sign-up limits accounts per network address, and every public request
is rate-limited per address, so the server must see each visitor's real
address. Caddy hands it on in `X-Forwarded-For`; the server takes the
right-most address in that header that is not loopback, private,
link-local or in `MIISIIJ_TRUSTED_PROXIES`. If there is none, the address is
unknown and open sign-up refuses.

Docker usually passes the visitor's address through to Caddy. Some setups
do not: rootless Docker, and IPv6 visitors when Docker's own IPv6 support is
off, reach Caddy from Docker's private gateway address instead. Then
open sign-up refuses those visitors, and because Caddy trusts headers from
private addresses, such a visitor could also claim any address in their own
`X-Forwarded-For` and get around the per-address limits. The account cap
still holds, which is why this guide only uses open sign-up as the
one-account door. To see what your server sees, open
`https://chat.example.org/admin/client-address?token=<admin token>` from a
phone on mobile data: `client_address` should be the phone's public
address.

## Backups

Everything the server keeps is in the data volume (`miisiij_miisiij-data`):
the SQLite database, attachments, people's encrypted message backups
(`archives/`) and `secrets.env`. A backup holds
ciphertext, public keys, usernames and the server's own secrets. It never
holds message text or anyone's private keys, because the server never has
them. It is still worth encrypting, because of the usernames and secrets.

`deploy/backup.sh` makes an encrypted backup with `age` while the server
keeps running (SQLite's online backup), and checks the copy's integrity
first. The server image does not include `age`, so run it in a throwaway
container that mounts the data volume:

```
age-keygen -o miisiij-backup.key      # once, on a computer that is not the server; keep it safe
docker run --rm -v miisiij_miisiij-data:/data:ro -v "$PWD":/work -w /work debian:bookworm-slim \
  sh -c 'apt-get update -qq && apt-get install -y -qq age sqlite3 >/dev/null &&
         deploy/backup.sh /data miisiij-$(date +%F).tar.age <age1... public key printed by age-keygen>'
```

Copy the `.tar.age` file off the server. To restore, stop the server, then
restore into an empty volume with `deploy/restore.sh` and the key file the
same way, and start the server again:

```
docker compose -f deploy/docker-compose.yml down
docker volume rm miisiij_miisiij-data          # only after you have checked the backup file
docker volume create miisiij_miisiij-data
docker run --rm -v miisiij_miisiij-data:/data -v "$PWD":/work -w /work debian:bookworm-slim \
  sh -c 'apt-get update -qq && apt-get install -y -qq age sqlite3 >/dev/null &&
         deploy/restore.sh miisiij-2026-12-09.tar.age /data miisiij-backup.key'
docker compose -f deploy/docker-compose.yml up -d
```

Restoring an old backup has one consequence worth knowing: devices that are
ahead of the restored state keep working, but messages that were queued
after the backup and not yet delivered are gone, and any conversation whose
membership changed after the backup will reject sends until one member's
app re-sends its change. Restore the newest backup. The restore drill and
its result are in TEST_RESULTS.md.

## Upgrades

```
git pull
docker compose -f deploy/docker-compose.yml up -d --build
```

Back up first. Database changes are forward-only migrations applied at
start, so an upgrade that changes the layout cannot be undone by starting
older code; restore the backup instead. The build compiles Rust and needs
more memory than the server uses while running; on a machine with less
than about 4 GB, add swap for the build or build the image elsewhere.

## Try it on one computer first

`deploy/docker-compose.local.yml` runs the same image on one computer, with
no domain name and nothing reachable from outside it. Caddy makes its own
certificate for `localhost`, so the browser warns once. The one-account
door is open, as in the real setup.

```
docker compose -f deploy/docker-compose.local.yml up -d --build
# open https://localhost:8443/ and choose "Start a new family"
docker compose -f deploy/docker-compose.local.yml exec miisiij miisiij-server invite
# a second browser profile opens https://localhost:8443/i/<code>
docker compose -f deploy/docker-compose.local.yml down -v     # stops it and deletes its data
```

Every request reaches this trial server through Docker's port forwarding,
so it cannot tell visitors' addresses apart and counts them all as one
(`MIISIIJ_TRUST_PROXY=0`, which only this file sets). Calls between two
browsers on the same computer may connect; calls from other devices will
not.

## Local development

Without Docker, for working on the code:

```
scripts/dev-up.sh                 # server on 127.0.0.1:7480, LiveKit on 7880 to 7882
scripts/build-web-core.sh         # the engine for browsers
scripts/build-ios-core.sh         # the engine for iPhone
```

`scripts/dev-up.sh` needs `livekit-server` installed and prints an
invitation code.
