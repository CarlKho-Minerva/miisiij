#!/bin/bash
# Checks a tree that is about to be published and fails, listing every
# offending line, if it holds anything that must stay private.
#   scripts/check-public.sh <dir> [--private-patterns <file> | --no-private]
#
# What it looks for:
#   - paths that must never be in the tree (owner's status log, store files,
#     design history, live test results, build output, private files);
#   - local paths;
#   - the owner's name outside the copyright line, the contact address and
#     the default server's host name, and the owner's own hosting;
#   - invitation links or codes that look real;
#   - picture files that still carry metadata;
#   - the patterns in a private file that is kept outside the published tree
#     because the patterns themselves are private: addresses of private
#     machines, names of real people, private tools and systems, and the
#     wording the owner does not publish. Without --private-patterns or
#     --no-private the script refuses to run, so a missing file is never
#     mistaken for a clean result;
#   - any gitleaks finding (gitleaks must be installed);
#   - a LICENSE with the GNU AGPL version 3, and a licence named in every
#     Cargo.toml and package.json.
# Exit 0: clean. Exit 1: something was found. Exit 2: the check could not run.
set -euo pipefail

DIR="${1:-}"
[ -n "$DIR" ] && [ -d "$DIR" ] || { echo "usage: $0 <dir> [--private-patterns <file> | --no-private]" >&2; exit 2; }
shift
PRIVATE=""
NO_PRIVATE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --private-patterns) PRIVATE="${2:?file}"; shift 2 ;;
    --no-private) NO_PRIVATE=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
if [ -z "$PRIVATE" ] && [ "$NO_PRIVATE" = 0 ]; then
  echo "give --private-patterns <file>, or --no-private to skip the private patterns on purpose" >&2
  exit 2
fi
if [ -n "$PRIVATE" ] && [ ! -s "$PRIVATE" ]; then
  echo "private patterns file $PRIVATE is missing or empty" >&2
  exit 2
fi
command -v python3 >/dev/null || { echo "python3 is needed" >&2; exit 2; }
command -v gitleaks >/dev/null || { echo "gitleaks is needed (https://github.com/gitleaks/gitleaks)" >&2; exit 2; }

DIR="$(cd "$DIR" && pwd)"
FAIL=0

echo "== content checks"
if ! python3 -I - "$DIR" "$PRIVATE" <<'PY'
import os, re, sys, json

root, private_file = sys.argv[1], sys.argv[2]
problems = []

def report(path, line_no, group, text):
    text = text.strip()
    if len(text) > 160:
        text = text[:157] + "..."
    problems.append(f"{path}:{line_no}: [{group}] {text}")

# Paths that must never be published.
FORBIDDEN_PATHS = [
    (r"^STATUS\.md$", "the owner's status log"),
    (r"^DEPLOYMENT-PRIVATE\.md$", "the owner's hosting notes"),
    (r"^scripts/private-patterns\.txt$", "the private patterns"),
    (r"^scripts/(export-public\.sh|selfhost-trial\.mjs)$", "a script that belongs to the private repository"),
    (r"^clients/ios/store/", "App Store listing, notes and receipts"),
    (r"^design/(?!tokens\.md$)", "design history"),
    (r"^tests/live/results/", "live test results"),
    (r"^deploy/(oh\.sh|release\.sh|Dockerfile\.prebuilt)$", "the owner's hosting tools"),
    (r"^openhost\.toml$", "the owner's hosting manifest"),
    (r"(^|/)(target|target-[^/]*|node_modules|dist|build|DerivedData|test-results|playwright-report|\.dev-data-[^/]*)/", "build output"),
    (r"(^|/)\.git/", "git metadata"),
    (r"(^|/)\.DS_Store$", "Finder metadata"),
    (r"(^|/)(\.env|secrets\.env|miisiij\.env)$", "a settings file"),
    (r"\.(p8|key|tar\.age|xcuserstate)$", "a key, backup or user state file"),
    (r"(^|/)xcuserdata/", "Xcode user data"),
    (r"^clients/web/src/core/pkg/", "built web engine"),
    (r"^clients/ios/MiisiijCore/MiisiijFFI\.xcframework/", "built iPhone engine"),
]

# Allowed on purpose: the copyright holder, the contact address and the
# default server's host name. They are removed from a line before the name
# checks run.
ALLOWED = [
    re.compile(r"Copyright \(C\) 2026 Carl Kho"),
    re.compile(r"carl@themildlyusefulcompany\\?\.com", re.I),
    re.compile(r"miisiij\\?\.carl\\?\.selfhost\\?\.imbue\\?\.com", re.I),
]

GROUPS = {
    "local path": [r"(?-i:/Users/)", r"(?-i:/home/[a-z])", r"~/\.config/", r"\bCODELocalProjects\b"],
    "the owner's name": [r"\bcarl\b"],
    "the owner's hosting": [r"\bimbue\b", r"\bselfhost\b", r"\bthe zone\b", r"\bzone's\b", r"openhost zone"],
    "invitation code": [r"/i/[a-z2-7]{20,}", r"(?<![a-z0-9_])(?=[a-z2-7]*[2-7])[a-z2-7]{26}(?![a-z0-9_])"],
}
# Lock files are generated package lists; they are checked for paths and
# private patterns only.
LOCK_FILES = re.compile(r"(^|/)(Cargo\.lock|package-lock\.json|Package\.resolved)$")
LOCK_GROUPS = {"local path"}
# This script is itself a list of patterns: only the private ones apply to it.
SELF = "scripts/check-public.sh"

compiled = {g: [re.compile(p, re.I) for p in ps] for g, ps in GROUPS.items()}

# The private file: one regular expression per line, matched
# case-insensitively. "[name]" starts a group of patterns; "[name | skip lock
# files]" exempts the generated lock files from that group. Lines starting
# with # are comments.
private = []
if private_file:
    group, skip_locks = "private pattern", False
    for raw in open(private_file, encoding="utf-8"):
        raw = raw.rstrip("\n")
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        head = re.fullmatch(r"\[(.+?)\]", raw.strip())
        if head:
            parts = [x.strip() for x in head.group(1).split("|")]
            group, skip_locks = parts[0], "skip lock files" in parts[1:]
            continue
        private.append((group, skip_locks, re.compile(raw, re.I)))
    if not private:
        print("the private patterns file holds no patterns", file=sys.stderr)
        sys.exit(2)

def png_has_metadata(b):
    i = 8
    while i + 8 <= len(b):
        n = int.from_bytes(b[i:i + 4], "big")
        kind = b[i + 4:i + 8]
        if kind in (b"tEXt", b"iTXt", b"zTXt", b"eXIf", b"tIME"):
            return kind.decode()
        i += 12 + n
    return None

def jpeg_has_metadata(b):
    i = 2
    while i + 4 <= len(b) and b[i] == 0xFF:
        marker = b[i + 1]
        if marker in (0xD9, 0xDA):
            break
        n = int.from_bytes(b[i + 2:i + 4], "big")
        seg = b[i + 4:i + 2 + n]
        if marker == 0xE1 or marker == 0xED or marker == 0xFE:
            return {0xE1: "EXIF/XMP", 0xED: "IPTC", 0xFE: "comment"}[marker]
        i += 2 + n
    return None

files = 0
for dirpath, dirnames, filenames in os.walk(root):
    dirnames.sort()
    for name in sorted(filenames):
        full = os.path.join(dirpath, name)
        rel = os.path.relpath(full, root)
        files += 1
        for pattern, why in FORBIDDEN_PATHS:
            if re.search(pattern, rel):
                report(rel, 0, "forbidden path", why)
        if os.path.islink(full):
            continue
        data = open(full, "rb").read()
        if data.startswith(b"\x89PNG\r\n\x1a\n"):
            meta = png_has_metadata(data)
            if meta:
                report(rel, 0, "picture metadata", f"PNG {meta} chunk")
            continue
        if data.startswith(b"\xff\xd8"):
            meta = jpeg_has_metadata(data)
            if meta:
                report(rel, 0, "picture metadata", f"JPEG {meta} segment")
            continue
        if b"\x00" in data[:8192]:
            # Other binary files: only the private patterns and paths apply.
            text = data.decode("latin-1")
            for group, _, rx in private:
                if rx.search(text):
                    report(rel, 0, group, "(in a binary file)")
            if b"/Users/" in data:
                report(rel, 0, "local path", "(in a binary file)")
            continue
        text = data.decode("utf-8", errors="replace")
        is_lock = bool(LOCK_FILES.search(rel))
        for no, line in enumerate(text.splitlines(), 1):
            for group, skip_locks, rx in private:
                if is_lock and skip_locks:
                    continue
                if rx.search(line):
                    report(rel, no, group, line)
            if rel == SELF:
                continue
            checked = line
            for rx in ALLOWED:
                checked = rx.sub(" ", checked)
            for group, rxs in compiled.items():
                if is_lock and group not in LOCK_GROUPS:
                    continue
                for rx in rxs:
                    if rx.search(checked):
                        report(rel, no, group, line)
                        break

# Licence.
lic = os.path.join(root, "LICENSE")
if not os.path.isfile(lic):
    report("LICENSE", 0, "licence", "missing")
else:
    t = open(lic, encoding="utf-8").read()
    if "GNU AFFERO GENERAL PUBLIC LICENSE" not in t or "Version 3, 19 November 2007" not in t or "END OF TERMS AND CONDITIONS" not in t:
        report("LICENSE", 0, "licence", "is not the full GNU AGPL version 3 text")

ws_license = False
manifests = []
for dirpath, dirnames, filenames in os.walk(root):
    dirnames[:] = [d for d in dirnames if d not in ("node_modules", "target", ".git")]
    for name in filenames:
        if name in ("Cargo.toml", "package.json"):
            manifests.append(os.path.relpath(os.path.join(dirpath, name), root))
for rel in sorted(manifests):
    t = open(os.path.join(root, rel), encoding="utf-8").read()
    if rel.endswith("package.json"):
        try:
            ok = json.loads(t).get("license") == "AGPL-3.0-only"
        except ValueError:
            ok = False
        if not ok:
            report(rel, 0, "licence", 'no "license": "AGPL-3.0-only"')
        continue
    if rel == "Cargo.toml" and re.search(r'(?ms)^\[workspace\.package\].*?^license\s*=\s*"AGPL-3\.0-only"', t):
        ws_license = True
    sections = re.split(r"(?m)^\[", t)
    pkg = next((s for s in sections if s.startswith("package]")), None)
    if pkg is None:
        continue
    if re.search(r'(?m)^license\s*=\s*"AGPL-3\.0-only"', pkg):
        continue
    if re.search(r"(?m)^license\.workspace\s*=\s*true", pkg):
        continue
    report(rel, 0, "licence", "the package names no licence")
for rel in sorted(manifests):
    if rel.endswith("Cargo.toml") and rel != "Cargo.toml":
        t = open(os.path.join(root, rel), encoding="utf-8").read()
        if re.search(r"(?m)^license\.workspace\s*=\s*true", t) and not ws_license:
            report(rel, 0, "licence", "inherits a licence the workspace does not set")

print(f"{files} files read, {len(manifests)} manifests, {len(private)} private patterns")
for p in problems:
    print(p)
sys.exit(1 if problems else 0)
PY
then
  FAIL=1
fi

echo "== gitleaks"
REPORT="$(mktemp)"
trap 'rm -f "$REPORT"' EXIT
set +e
GL_CONFIG=()
[ -f "$DIR/.gitleaks.toml" ] && GL_CONFIG=(--config "$DIR/.gitleaks.toml")
gitleaks dir "$DIR" "${GL_CONFIG[@]+"${GL_CONFIG[@]}"}" --redact --no-banner --log-level error -f json -r "$REPORT"
GL=$?
set -e
if [ "$GL" -ne 0 ]; then
  if [ -s "$REPORT" ]; then
    python3 -I - "$REPORT" "$DIR" <<'PY2'
import json, os, sys
for f in json.load(open(sys.argv[1])):
    print(f"{os.path.relpath(f['File'], sys.argv[2])}:{f['StartLine']}: [gitleaks] rule {f['RuleID']}")
PY2
  else
    echo "gitleaks failed to run (exit $GL)"
  fi
  FAIL=1
else
  echo "no findings"
fi

if [ "$FAIL" -ne 0 ]; then
  echo "CHECK FAILED: the tree in $DIR is not fit to publish." >&2
  exit 1
fi
echo "CHECK PASSED: $DIR"
