#!/bin/bash
# Same as ../../scripts/dev-up.sh (same ports, keys and data folder), but it
# runs on the bash 3.2 that ships with macOS, which has no `wait -n`.
#   clients/web/scripts/local-servers.sh                 # server 7490, LiveKit 7890-7892
#   MIISIIJ_OPEN_SIGNUP=1 clients/web/scripts/local-servers.sh   # also lets people start without an invitation
#   MIISIIJ_SERVER_BIN=target/debug/miisiij-server ...   # use a server already built, without cargo
# LIVEKIT_PUBLIC_URL defaults to the Vite server on 5199, which proxies /rtc
# to LiveKit, so the web app reaches everything on one origin.
set -euo pipefail
cd "$(dirname "$0")/../../.."
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
BASE="${PORT_BASE:-7490}"
LK=$((BASE + 400))
DATA="${MIISIIJ_DEV_DATA:-$PWD/.dev-data-$BASE}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target-srv}"
mkdir -p "$DATA"
if [ -n "${MIISIIJ_SERVER_BIN:-}" ]; then
  BIN="$MIISIIJ_SERVER_BIN"
else
  cargo build -q --release -p miisiij-server
  BIN="$CARGO_TARGET_DIR/release/miisiij-server"
fi
cat > "$DATA/livekit.yaml" <<YAML
port: $LK
bind_addresses: ["127.0.0.1"]
rtc:
  tcp_port: $((LK + 1))
  udp_port: $((LK + 2))
  use_external_ip: false
  node_ip: ${NODE_IP:-127.0.0.1}
keys:
  devkey: devsecret-devsecret-devsecret-00
logging:
  level: info
YAML
livekit-server --config "$DATA/livekit.yaml" > "$DATA/livekit.log" 2>&1 &
LK_PID=$!
export MIISIIJ_DATA_DIR="$DATA" MIISIIJ_LISTEN="127.0.0.1:$BASE"
export LIVEKIT_URL="${LIVEKIT_PUBLIC_URL:-ws://127.0.0.1:5199}" LIVEKIT_API_KEY=devkey LIVEKIT_API_SECRET=devsecret-devsecret-devsecret-00
export MIISIIJ_ADMIN_TOKEN="${MIISIIJ_ADMIN_TOKEN:-dev-admin}"
export MIISIIJ_CORS_ORIGINS="${MIISIIJ_CORS_ORIGINS:-http://127.0.0.1:5199,http://localhost:5199,tauri://localhost}"
[ -n "${MIISIIJ_WEB_DIR:-}" ] && export MIISIIJ_WEB_DIR
# Open sign-up stays off unless the caller turns it on.
[ -n "${MIISIIJ_OPEN_SIGNUP:-}" ] && export MIISIIJ_OPEN_SIGNUP
echo "invitation code: $("$BIN" invite --uses 50 --days 7)"
echo "server http://127.0.0.1:$BASE   calls ws://127.0.0.1:$LK"
"$BIN" serve &
SRV_PID=$!
trap 'kill $LK_PID $SRV_PID 2>/dev/null || true' EXIT INT TERM
while kill -0 $LK_PID 2>/dev/null && kill -0 $SRV_PID 2>/dev/null; do sleep 1; done
echo "one of the servers stopped" >&2
exit 1
