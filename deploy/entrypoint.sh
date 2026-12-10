#!/bin/bash
# Starts the three processes and exits if any of them does, so Docker (or the
# hosting platform) restarts the container as a whole.
set -euo pipefail

DATA="${OPENHOST_APP_DATA_DIR:-${MIISIIJ_DATA_DIR:-/data}}"
mkdir -p "$DATA"

# Secrets are generated once and kept with the data. They are never printed.
SECRETS="$DATA/secrets.env"
if [ ! -f "$SECRETS" ]; then
  umask 077
  rand() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
  {
    echo "LIVEKIT_API_KEY=mk$(rand 8)"
    echo "LIVEKIT_API_SECRET=$(rand 32)"
    echo "MIISIIJ_ADMIN_TOKEN=$(rand 24)"
  } > "$SECRETS"
fi
set -a
# shellcheck disable=SC1090
. "$SECRETS"
set +a

HOST="${MIISIIJ_PUBLIC_HOST:-}"
if [ -z "$HOST" ] && [ -n "${OPENHOST_ZONE_DOMAIN:-}" ]; then
  HOST="${OPENHOST_APP_NAME:-miisiij}.${OPENHOST_ZONE_DOMAIN}"
fi
if [ -z "$HOST" ]; then
  echo "Set MIISIIJ_PUBLIC_HOST to the public host name of this server." >&2
  exit 64
fi

export MIISIIJ_DATA_DIR="$DATA"
export MIISIIJ_LISTEN="127.0.0.1:7480"
# https everywhere except in the isolated network test rig, which has no
# certificates and sets MIISIIJ_PUBLIC_SCHEME=http.
SCHEME="${MIISIIJ_PUBLIC_SCHEME:-https}"
if [ "$SCHEME" = "http" ]; then WS_SCHEME=ws; else WS_SCHEME=wss; fi
export MIISIIJ_PUBLIC_URL="$SCHEME://$HOST"
export MIISIIJ_WEB_DIR="/app/web"
# Behind Caddy the server reads the visitor's address from X-Forwarded-For.
# Only the single-computer trial (deploy/docker-compose.local.yml) sets 0.
export MIISIIJ_TRUST_PROXY="${MIISIIJ_TRUST_PROXY:-1}"
# Extra ranges that count as our own proxies, for both Caddy and the server
# (see deploy/Caddyfile). Caddy needs them space separated.
MIISIIJ_TRUSTED_PROXIES="$(printf '%s' "${MIISIIJ_TRUSTED_PROXIES:-}" | tr ',' ' ')"
export MIISIIJ_TRUSTED_PROXIES
export MIISIIJ_MAX_BLOB_BYTES="${MIISIIJ_MAX_BLOB_BYTES:-52428800}"
export MIISIIJ_BLOB_QUOTA_BYTES="${MIISIIJ_BLOB_QUOTA_BYTES:-3221225472}"
export LIVEKIT_URL="$WS_SCHEME://$HOST"

LK=/tmp/livekit.yaml
{
  echo "port: 7880"
  echo "bind_addresses: [\"127.0.0.1\"]"
  echo "rtc:"
  echo "  tcp_port: 7881"
  echo "  udp_port: 7882"
  if [ -n "${MIISIIJ_NODE_IP:-}" ]; then
    echo "  use_external_ip: false"
    echo "  node_ip: ${MIISIIJ_NODE_IP}"
  else
    echo "  use_external_ip: true"
  fi
  echo "room:"
  echo "  empty_timeout: 60"
  echo "  departure_timeout: 20"
  echo "logging:"
  echo "  level: info"
  echo "keys:"
  echo "  ${LIVEKIT_API_KEY}: ${LIVEKIT_API_SECRET}"
} > "$LK"
chmod 600 "$LK"

# LiveKit checks its public address on the media port and then binds that
# same port; on a fresh start it sometimes loses that race and exits at
# once. Retry an early exit a few times here instead of restarting the
# whole container. An exit after it has run for a while still ends the
# container, so the platform restarts everything.
(
  tries=0
  while :; do
    started="$(date +%s)"
    livekit-server --config "$LK" || true
    ran=$(( $(date +%s) - started ))
    tries=$((tries + 1))
    if [ "$ran" -ge 30 ] || [ "$tries" -ge 10 ]; then exit 1; fi
    sleep 1
  done
) &
miisiij-server serve &
caddy run --config /app/Caddyfile --adapter caddyfile &

# The optional demo account (MIISIIJ_DEMO=1): an ordinary account that
# answers direct messages by itself, so a person with one device has someone
# to write to. It is restarted on its own and never takes the server down.
if [ "${MIISIIJ_DEMO:-0}" = "1" ] && command -v miisiij-demo >/dev/null; then
  export MIISIIJ_DEMO_DIR="$DATA/demo" MIISIIJ_DEMO_SERVER="http://127.0.0.1:7480"
  (
    sleep 4
    if [ ! -f "$MIISIIJ_DEMO_DIR/store" ]; then
      # The code is the first line; the full link follows on a second one.
      MIISIIJ_DEMO_INVITE="$(miisiij-server invite --uses 1 --days 1 | head -n 1 | awk '{print $1}')"
      export MIISIIJ_DEMO_INVITE
    fi
    while :; do
      miisiij-demo serve || true
      sleep 15
    done
  ) &
fi
wait -n
echo "a Miisiij process exited; stopping the container so it is restarted" >&2
exit 1
