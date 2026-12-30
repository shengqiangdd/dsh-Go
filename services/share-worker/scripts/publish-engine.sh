#!/usr/bin/env bash
# Publishes an engine-layer update feed (docs/design/engine-auto-update.md) to
# the public download bucket at DL_BASE_URL:
#
#   engine/<abi>/<archive>      the engine layer archive, immutable (versioned name)
#   engine/<abi>/SHA256SUMS     hashes of update.json and every archive
#   engine/<abi>/update.json    the feed the app reads (schema 1, offers[]), last
#
# The input is the directory tooling/engine_assets.py writes:
#
#   CF_TOKEN_FILE=<file> scripts/publish-engine.sh ../../engine [--dry-run] [--skip-verify]
#
#   CF_TOKEN_FILE      Cloudflare API token with Workers R2 Storage:Edit (same as publish-release.sh)
#   CF_ACCOUNT_ID      the account R2 lives in; else CF_ACCOUNT_ID_FILE, else wrangler.jsonc
#   DL_BUCKET          default dshgo-dl
#   DL_BASE_URL        default: wrangler.jsonc's DL_BASE_URL (https://dl.chimneys.ai/)
#   DL_LOCAL_ROOT      local testing: treat this directory as the dl bucket
#   R2_LOCAL_PERSIST   local testing: wrangler r2 object put --local --persist-to this dir
#
# It refuses to replace a live feed that has offers this directory does not
# contain: the feed only moves forward. Files already up with the same size are
# skipped; another size is refused, since an archive's name carries its version.
set -euo pipefail

usage() { echo "usage: CF_TOKEN_FILE=<file> $0 <feed dir> [--kind engine|container] [--dry-run] [--skip-verify]" >&2; exit 2; }
[[ $# -ge 1 ]] || usage
DIR=$(cd "$1" && pwd) || usage
shift
DRY=0
VERIFY=1
KIND=engine
while [[ $# -gt 0 ]]; do
  case "$1" in
    --kind) [[ $# -ge 2 ]] || usage; KIND=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --skip-verify) VERIFY=0; shift ;;
    *) usage ;;
  esac
done
[[ "$KIND" == engine || "$KIND" == container ]] || usage

cd "$(dirname "$0")/.."
die() { echo "publish-engine: $*" >&2; exit 1; }
note() { printf '  %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

source scripts/cloudflare.sh
DL_BUCKET=${DL_BUCKET-dshgo-dl}
DL_BASE_URL=${DL_BASE_URL-$(wrangler_json | jq -r '.vars.DL_BASE_URL // ""')}
[[ -z "$DL_BASE_URL" ]] || DL_BASE_URL="${DL_BASE_URL%/}/"
IMMUTABLE='public, max-age=31536000, immutable'
FEED_CACHE='public, max-age=300'
[[ "$DL_BASE_URL" =~ ^https://[^/?#]+/ || "$DL_BASE_URL" =~ ^http://127\.0\.0\.1[:/] ]] ||
  die "DL_BASE_URL must be https://…/ (got '${DL_BASE_URL}')"
[[ "$DL_BUCKET" =~ ^[a-z0-9][a-z0-9-]{1,62}$ ]] || die "DL_BUCKET is odd ($DL_BUCKET)"

for tool in jq curl python3 sha256sum; do command -v "$tool" >/dev/null || die "$tool is not on PATH"; done
LOCAL=${DL_LOCAL_ROOT:-}
if [[ -z "$LOCAL" && $DRY == 0 && -z "${R2_LOCAL_PERSIST:-}" ]]; then
  [[ -r "${CF_TOKEN_FILE:-}" && -s "${CF_TOKEN_FILE:-}" ]] || die "CF_TOKEN_FILE must name a readable, non-empty file"
  real_id "$ACCOUNT" || die "no Cloudflare account id: set CF_ACCOUNT_ID or write it to $ACCOUNT_FILE"
fi

# ── Validate the local feed directory ────────────────────────────────────
step "check $DIR"
python3 - "$DIR" "$KIND" <<'PY' || exit 1
import hashlib, json, os, re, sys
root = sys.argv[1]
kind = sys.argv[2]
ABIS = ("arm64-v8a", "x86_64")
NAME = re.compile(r"^[A-Za-z0-9._-]+\.tar\.xz$")
VERSION = re.compile(r"^[A-Za-z0-9._-]+$")
SHA = re.compile(r"^[0-9a-f]{64}$")

def fail(msg):
    print("publish-engine: " + msg, file=sys.stderr)
    sys.exit(1)

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

seen = 0
for abi in ABIS:
    directory = os.path.join(root, abi)
    feed_path = os.path.join(directory, "update.json")
    if not os.path.exists(feed_path):
        continue
    seen += 1
    try:
        feed = json.load(open(feed_path, encoding="utf-8"))
    except Exception as e:
        fail("%s: %s" % (feed_path, e))
    if feed.get("schema") != 1 or feed.get("abi") != abi:
        fail("%s: schema/abi mismatch" % feed_path)
    offers = feed.get("offers")
    if not isinstance(offers, list) or not offers:
        fail("%s: no offers" % feed_path)
    sums_path = os.path.join(directory, "SHA256SUMS")
    if not os.path.isfile(sums_path):
        fail("%s: missing SHA256SUMS" % directory)
    sums = {}
    for line in open(sums_path, encoding="utf-8"):
        line = line.rstrip("\n")
        if not line:
            continue
        digest, _, name = line.partition("  ")
        if not SHA.match(digest) or not name:
            fail("%s: bad line %r" % (sums_path, line))
        sums[name] = digest
    last_sequence = 0
    versions, archives = set(), set()
    for offer in offers:
        sequence = offer.get("sequence")
        version = offer.get("runtimeVersion")
        if not isinstance(sequence, int) or sequence <= last_sequence:
            fail("%s: sequences must increase" % feed_path)
        last_sequence = sequence
        if not isinstance(version, str) or not VERSION.match(version) or version in versions:
            fail("%s: bad or duplicate runtimeVersion %r" % (feed_path, version))
        versions.add(version)
        if not isinstance(offer.get("baseId"), str) or not SHA.match(offer["baseId"]):
            fail("%s: bad baseId" % feed_path)
        if kind == "engine":
            layers = [offer.get("archive") or {}]
        else:
            layers = [offer.get("base") or {}, offer.get("engine") or {}]
        for archive in layers:
            name = archive.get("name")
            size = archive.get("size")
            digest = archive.get("sha256")
            if not isinstance(name, str) or not NAME.match(name) or name in archives:
                fail("%s: bad or duplicate archive name %r" % (feed_path, name))
            archives.add(name)
            if not isinstance(digest, str) or not SHA.match(digest):
                fail("%s: bad archive sha256" % feed_path)
            if not isinstance(size, int) or size <= 0:
                fail("%s: bad archive size" % feed_path)
            path = os.path.join(directory, name)
            if not os.path.isfile(path):
                fail("%s: archive %s is missing" % (directory, name))
            if os.path.getsize(path) != size or sha256(path) != digest:
                fail("%s: %s does not match its size/sha256" % (directory, name))
            if sums.get(name) != digest:
                fail("%s: SHA256SUMS does not list %s" % (directory, name))
    if sums.get("update.json") != sha256(feed_path):
        fail("%s: SHA256SUMS does not match update.json" % directory)
    for name in sums:
        if name != "update.json" and name not in archives:
            fail("%s: SHA256SUMS lists %s, not in the feed" % (directory, name))
    print("  %s: %d offer(s), %s" % (abi, len(offers), ", ".join(sorted(archives))))
if seen == 0:
    fail("no <abi>/update.json under %s" % root)
PY

# ── Refuse to replace a live feed that is ahead of this directory ────────
for abi in arm64-v8a x86_64; do
  [[ -f "$DIR/$abi/update.json" ]] || continue
  local_feed="$DIR/$abi/update.json"
  remote="$DL_BASE_URL""$KIND/$abi/update.json"
  if [[ -n "$LOCAL" ]]; then
    if [[ -f "$LOCAL/$KIND/$abi/update.json" ]]; then
      code=200
      cp "$LOCAL/$KIND/$abi/update.json" "$DIR/.live-$abi.json"
    else
      code=404
    fi
  else
    code=$(curl -sS --retry 3 --retry-all-errors -o /dev/null -w '%{http_code}' "$remote" 2>/dev/null || echo 000)
  fi
  case "$code" in
    404) note "$abi: no live feed yet" ;;
    200)
      [[ -n "$LOCAL" ]] || curl -fsS --retry 3 --retry-all-errors "$remote" -o "$DIR/.live-$abi.json" || die "can't read $remote"
      python3 - "$DIR/.live-$abi.json" "$local_feed" "$KIND" <<'PY' || { rm -f "$DIR/.live-$abi.json"; exit 1; }
import json, sys
live = json.load(open(sys.argv[1], encoding="utf-8"))
local = json.load(open(sys.argv[2], encoding="utf-8"))
kind = sys.argv[3]
if live.get("schema") != 1 or live.get("abi") != local.get("abi"):
    sys.exit("publish-engine: live feed has another schema/abi")
mine = {o.get("sequence"): o for o in local.get("offers", []) if isinstance(o, dict)}
for offer in live.get("offers", []):
    if not isinstance(offer, dict):
        continue
    here = mine.get(offer.get("sequence"))
    if here is None:
        sys.exit("publish-engine: live feed has sequence %r that %s lacks; publish a feed built from the live one"
                 % (offer.get("sequence"), sys.argv[2]))
    keys = ("runtimeVersion", "baseId", "archive") if kind == "engine" else ("runtimeVersion", "baseId", "base", "engine")
    for key in keys:
        if here.get(key) != offer.get(key):
            sys.exit("publish-engine: sequence %r differs from the live feed (%s)" % (offer.get("sequence"), key))
PY
      rm -f "$DIR/.live-$abi.json"
      note "$abi: live feed is contained in this one" ;;
    *) die "can't check $remote (HTTP $code); not publishing" ;;
  esac
done

# ── Upload ───────────────────────────────────────────────────────────────
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
R2_ID=''
r2_put() { # KEY FILE CONTENT-TYPE CACHE-CONTROL
  local headers=(--header-upload "Content-Type: $3") meta=(--content-type "$3")
  [[ -z "${4:-}" ]] || { headers+=(--header-upload "Cache-Control: $4"); meta+=(--cache-control "$4"); }
  if [[ -n "$LOCAL" ]]; then
    if [[ $DRY == 1 ]]; then note "[dry-run] $LOCAL/$1 <- $2"; return; fi
    install -D -m 644 "$2" "$LOCAL/$1"
  elif [[ -n "${R2_LOCAL_PERSIST:-}" ]]; then
    if [[ $DRY == 1 ]]; then note "[dry-run] wrangler r2 object put $DL_BUCKET/$1 --local"; return; fi
    WRANGLER_SEND_METRICS=false npx --no-update-notifier wrangler r2 object put "$DL_BUCKET/$1" --file "$2" "${meta[@]}" \
      --local --persist-to "$R2_LOCAL_PERSIST" >"$TMP/wrangler.log" 2>&1 || { cat "$TMP/wrangler.log" >&2; die "upload of $1 failed"; }
  elif command -v rclone >/dev/null; then
    if [[ $DRY == 1 ]]; then note "[dry-run] rclone copyto $2 r2:$DL_BUCKET/$1"; return; fi
    if [[ -z "$R2_ID" ]]; then
      local verify
      for verify in user "accounts/$ACCOUNT"; do
        R2_ID=$(printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '[:space:]' <"$CF_TOKEN_FILE")" |
          curl -sS --retry 3 -K - "https://api.cloudflare.com/client/v4/$verify/tokens/verify" | jq -r '.result.id // empty')
        [[ -n "$R2_ID" ]] && break
      done
      [[ -n "$R2_ID" ]] || die "can't derive R2 S3 credentials from the token"
    fi
    RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true \
      RCLONE_CONFIG_R2_ENDPOINT="https://$ACCOUNT.r2.cloudflarestorage.com" \
      RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ID" \
      RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$(tr -d '[:space:]' <"$CF_TOKEN_FILE" | sha256sum | cut -d' ' -f1)" \
      rclone copyto "$2" "r2:$DL_BUCKET/$1" --ignore-times "${headers[@]}" \
        --s3-chunk-size 8M --s3-upload-concurrency 4 --retries 5 --low-level-retries 30 \
        --stats 60s --stats-one-line --stats-log-level NOTICE || die "upload of $1 failed"
  else
    if [[ $DRY == 1 ]]; then note "[dry-run] wrangler r2 object put $DL_BUCKET/$1 --remote"; return; fi
    local try
    for try in 1 2 3; do
      CLOUDFLARE_API_TOKEN="$(cat "$CF_TOKEN_FILE")" CLOUDFLARE_ACCOUNT_ID="$ACCOUNT" WRANGLER_SEND_METRICS=false \
        npx wrangler r2 object put "$DL_BUCKET/$1" --file "$2" "${meta[@]}" --remote >/dev/null && break
      [[ $try == 3 ]] && die "upload of $1 failed"
    done
  fi
  note "uploaded $1"
}

# An archive already up with the same size is skipped (its bytes were checked
# when the feed was built); another size means the versioned name is wrong.
up() { # URL SIZE NAME
  [[ -z "$LOCAL" ]] || return 1
  local checked code length
  checked=$(curl -sS --retry 5 --retry-all-errors -o /dev/null -I -w '%{http_code} %header{content-length}\n' "$1" | tr -d '\r') || die "can't check $1 before upload"
  read -r code length <<<"$checked"
  [[ "$code" == 404 ]] && return 1
  [[ "$code" == 200 ]] || die "$1 answered HTTP $code; not uploading"
  [[ "$length" == "$2" ]] || die "$1 is already up with another size; the archive name must carry its version"
  note "already there: $3"
}

step "upload to ${LOCAL:-$DL_BASE_URL} (bucket $DL_BUCKET)"
for abi in arm64-v8a x86_64; do
  [[ -f "$DIR/$abi/update.json" ]] || continue
  if [[ "$KIND" == engine ]]; then
    names=$(jq -r '.offers[].archive.name' "$DIR/$abi/update.json")
  else
    names=$(jq -r '.offers[] | .base.name, .engine.name' "$DIR/$abi/update.json")
  fi
  while read -r name; do
    size=$(stat -c %s "$DIR/$abi/$name")
    if [[ $DRY == 0 ]] && up "$DL_BASE_URL""$KIND/$abi/$name" "$size" "$name"; then continue; fi
    r2_put "$KIND/$abi/$name" "$DIR/$abi/$name" application/octet-stream "$IMMUTABLE"
  done <<<"$names"
  r2_put "$KIND/$abi/SHA256SUMS" "$DIR/$abi/SHA256SUMS" 'text/plain; charset=utf-8' "$FEED_CACHE"
  # Last: the feed only points at archives that are already up.
  r2_put "$KIND/$abi/update.json" "$DIR/$abi/update.json" 'application/json; charset=utf-8' "$FEED_CACHE"
done

# ── Verify by downloading back ───────────────────────────────────────────
if [[ $VERIFY == 0 ]]; then
  note "skipped verification (--skip-verify)"
elif [[ $DRY == 1 ]]; then
  note "[dry-run] would download back every uploaded file and compare SHA-256"
else
  step "verify"
  for abi in arm64-v8a x86_64; do
    [[ -f "$DIR/$abi/update.json" ]] || continue
    if [[ "$KIND" == engine ]]; then
      names=$(jq -r '.offers[].archive.name' "$DIR/$abi/update.json")
    else
      names=$(jq -r '.offers[] | .base.name, .engine.name' "$DIR/$abi/update.json")
    fi
    for name in $names SHA256SUMS update.json; do
      want=$(sha256sum "$DIR/$abi/$name" | cut -d' ' -f1)
      if [[ -n "$LOCAL" ]]; then
        got=$(sha256sum "$LOCAL/$KIND/$abi/$name" | cut -d' ' -f1)
      else
        curl -fsS --http1.1 --retry 5 --retry-all-errors "$DL_BASE_URL""$KIND/$abi/$name" -o "$TMP/$name" ||
          die "can't download $KIND/$abi/$name back"
        got=$(sha256sum "$TMP/$name" | cut -d' ' -f1)
      fi
      [[ "$got" == "$want" ]] || die "$KIND/$abi/$name does not match after upload"
      note "ok - $KIND/$abi/$name"
    done
  done
fi

if [[ $DRY == 1 ]]; then
  echo "dry run done: nothing uploaded"
  exit 0
fi
echo "published $KIND feed: ${DL_BASE_URL}$KIND/<abi>/update.json"
