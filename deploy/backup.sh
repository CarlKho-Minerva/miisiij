#!/bin/bash
# Takes a consistent, encrypted backup of a Miisiij data directory.
#   deploy/backup.sh <data-dir> <output-file.tar.age> <age-recipient>
# <age-recipient> is the public key printed by `age-keygen` (it starts with
# "age1"). Keep the matching identity file somewhere that is not this server.
# The database is copied with SQLite's online backup, so the server keeps
# running. The result holds only what the server holds: ciphertext, public
# keys and routing data. It is still encrypted, because it includes the
# server's own secrets and everyone's usernames.
set -euo pipefail
DATA="${1:?data directory}"; OUT="${2:?output file}"; TO="${3:?age recipient (age1...)}"
command -v age >/dev/null || { echo "install age (https://age-encryption.org)" >&2; exit 69; }
command -v sqlite3 >/dev/null || { echo "install sqlite3" >&2; exit 69; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/data"
DB="$(ls "$DATA"/*.db 2>/dev/null | head -1)"
[ -n "$DB" ] || { echo "no database found in $DATA" >&2; exit 66; }
sqlite3 "$DB" ".backup '$WORK/data/$(basename "$DB")'"
[ "$(sqlite3 "$WORK/data/$(basename "$DB")" 'PRAGMA integrity_check;')" = "ok" ] || { echo "the copied database failed its integrity check" >&2; exit 70; }
[ -f "$DATA/secrets.env" ] && cp -p "$DATA/secrets.env" "$WORK/data/"
[ -d "$DATA/blobs" ] && cp -Rp "$DATA/blobs" "$WORK/data/blobs" && rm -rf "$WORK/data/blobs/tmp"
[ -d "$DATA/archives" ] && cp -Rp "$DATA/archives" "$WORK/data/archives" && rm -rf "$WORK/data/archives/tmp"
[ -d "$DATA/diagnostics" ] && cp -Rp "$DATA/diagnostics" "$WORK/data/diagnostics"
tar -C "$WORK" -cf - data | age -e -r "$TO" -o "$OUT"
echo "backup written: $OUT ($(wc -c < "$OUT" | tr -d ' ') bytes)"
