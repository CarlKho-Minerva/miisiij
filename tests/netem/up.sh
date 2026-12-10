#!/bin/bash
# Builds the server image from the repository and starts the lab.
set -euo pipefail
cd "$(dirname "$0")"
export DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/miisiij/docker.sock}"
docker build -q -t miisiij:test ../.. >/dev/null
docker compose up -d --build --wait 2>&1 | tail -5 || docker compose up -d --build
for i in $(seq 1 40); do
  if docker exec -e NODE_TLS_REJECT_UNAUTHORIZED=0 miisiij-netem-alice-1 node -e "fetch('https://server:8443/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then echo "lab is up"; exit 0; fi
  sleep 1
done
echo "the server did not answer inside the lab" >&2; docker compose logs server | tail -30; exit 1
