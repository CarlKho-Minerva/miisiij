#!/bin/bash
# Runs a local Miisiij server and a local LiveKit call server for
# development. Nothing here is reachable from outside this computer.
#   scripts/dev-up.sh                 # ports 7480 (server), 7880-7882 (calls)
#   PORT_BASE=7490 scripts/dev-up.sh  # a second, separate instance for tests
# Prints one invitation code on start. Ctrl-C stops both.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
BASE="${PORT_BASE:-7480}"
LK=$((BASE + 400))
DATA="${MIISIIJ_DEV_DATA:-$PWD/.dev-data-$BASE}"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target-srv}"
mkdir -p "$DATA"
cargo build -q --release -p miisiij-server
BIN="$CARGO_TARGET_DIR/release/miisiij-server"

cat > "$DATA/livekit.yaml" <<YAML
port: $LK
bind_addresses: ["127.0.0.1"]
rtc:
  tcp_port: $((LK + 1))
  udp_port: $((LK + 2))
  use_external_ip: false
  node_ip: ${NODE_IP:-127.0.0.1}
  enable_loopback_candidate: true
keys:
  devkey: devsecret-devsecret-devsecret-00
logging:
  level: info
YAML
livekit-server --config "$DATA/livekit.yaml" > "$DATA/livekit.log" 2>&1 &
LK_PID=$!
trap 'kill $LK_PID $SRV_PID 2>/dev/null || true' EXIT INT TERM

export MIISIIJ_DATA_DIR="$DATA" MIISIIJ_LISTEN="127.0.0.1:$BASE"
export LIVEKIT_URL="${LIVEKIT_PUBLIC_URL:-ws://127.0.0.1:$LK}" LIVEKIT_API_KEY=devkey LIVEKIT_API_SECRET=devsecret-devsecret-devsecret-00
export MIISIIJ_ADMIN_TOKEN="${MIISIIJ_ADMIN_TOKEN:-dev-admin}"
export MIISIIJ_CORS_ORIGINS="${MIISIIJ_CORS_ORIGINS:-http://127.0.0.1:5199,http://localhost:5199,tauri://localhost}"
[ -d clients/web/dist ] && export MIISIIJ_WEB_DIR="$PWD/clients/web/dist"
echo "invitation code: $("$BIN" invite --uses 20 --days 7)"
echo "server http://127.0.0.1:$BASE   calls ws://127.0.0.1:$LK   admin http://127.0.0.1:$BASE/admin?token=$MIISIIJ_ADMIN_TOKEN"
"$BIN" serve &
SRV_PID=$!
# macOS ships bash 3.2, which has no `wait -n`: poll both instead.
while kill -0 $LK_PID 2>/dev/null && kill -0 $SRV_PID 2>/dev/null; do sleep 1; done
