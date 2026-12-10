#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/miisiij/docker.sock}"
docker compose down -v
