#!/bin/bash
# Restores a backup made by backup.sh into an EMPTY data directory.
#   deploy/restore.sh <backup.tar.age> <new-data-dir> <age-identity-file>
# Stop the server first. Nothing is overwritten: the target must not exist
# or must be empty.
set -euo pipefail
IN="${1:?backup file}"; DATA="${2:?target data directory}"; ID="${3:?age identity file}"
if [ -d "$DATA" ] && [ -n "$(ls -A "$DATA" 2>/dev/null)" ]; then
  echo "$DATA is not empty; restore into a fresh directory and then switch over" >&2; exit 73
fi
mkdir -p "$DATA"
age -d -i "$ID" "$IN" | tar -C "$DATA" --strip-components=1 -xf -
DB="$(ls "$DATA"/*.db | head -1)"
[ "$(sqlite3 "$DB" 'PRAGMA integrity_check;')" = "ok" ] || { echo "the restored database failed its integrity check" >&2; exit 70; }
echo "restored into $DATA"
