#!/usr/bin/env bash
# Publish an album's photos in object storage:
#   1. check photo-urls-<album>.txt matches what is in the bucket
#   2. make every full-size photo publicly readable
#   3. download the originals to a temp dir and build thumbnails with sips
#   4. upload the thumbnails, public and as image/jpeg, to public/<album>/thumbs/
#   5. check every photo and thumbnail URL loads without credentials
#
# Usage:
#   scripts/publish-album.sh <album>           e.g. scripts/publish-album.sh 202612
#   scripts/publish-album.sh --check <album>   only run step 5
#
# Requires: macOS (sips), curl, and linode-cli with Object Storage keys saved in
# its config (`linode-cli obj` signs S3 requests with those keys, not the token).
#
# Environment:
#   LINODE_TOKEN   Linode API token (required; passed to linode-cli)
#   OBJ_BUCKET     default: cloudnativevalencia-photos-prod
#   OBJ_CLUSTER    default: es-mad-1
#   THUMB_SIZE     longest edge in px, default: 600 (matches existing albums)
#   THUMB_QUALITY  JPEG quality 0-100, default: 70 (matches existing albums)
#   JOBS           parallel requests, default: 8
#
# Safe to re-run: ACLs are re-applied and thumbnails are overwritten.

set -euo pipefail
export LC_ALL=C

BUCKET="${OBJ_BUCKET:-cloudnativevalencia-photos-prod}"
CLUSTER="${OBJ_CLUSTER:-es-mad-1}"
THUMB_SIZE="${THUMB_SIZE:-600}"
THUMB_QUALITY="${THUMB_QUALITY:-70}"
JOBS="${JOBS:-8}"
BASE_URL="https://${BUCKET}.${CLUSTER}.linodeobjects.com/"

# linode-cli's `obj put` stores files as binary/octet-stream and has no option
# to change it, so browsers may download thumbnails instead of showing them.
# This runs linode-cli unchanged but adds ContentType=image/jpeg to uploads.
PUT_JPEG_WRAPPER='
import sys

from boto3.s3.transfer import S3Transfer

_orig = S3Transfer.upload_file


def upload_file(self, filename, bucket, key, callback=None, extra_args=None):
    extra = {**(extra_args or {}), "ContentType": "image/jpeg"}
    return _orig(self, filename, bucket, key, callback=callback, extra_args=extra)


S3Transfer.upload_file = upload_file

from linodecli import main  # noqa: E402

sys.argv[0] = "linode-cli"
main()
'

die() {
  echo "error: $*" >&2
  exit 1
}

log() {
  echo "==> $*"
}

usage() {
  sed -n '9,11p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# Print how many URLs returned each "status content-type" pair, and fail
# unless all of them are "200 image/jpeg".
check_urls() {
  local label=$1 file=$2 results bad
  results=$(xargs -n 1 -P "$JOBS" curl -s -o /dev/null -I -m 30 \
    -w '%{http_code} %{content_type}\n' <"$file")
  echo "$label:"
  echo "$results" | sort | uniq -c | sed 's/^/  /'
  bad=$(echo "$results" | grep -vc '^200 image/jpeg$' || true)
  [[ $bad -eq 0 ]]
}

# Find a Python that can import linodecli and boto3: linode-cli's own
# interpreter (from its shebang) first, then python3.
find_linode_python() {
  local shebang candidate
  local -a interp
  shebang=$(head -n 1 "$(command -v linode-cli)")
  if [[ $shebang == '#!'* ]]; then
    read -r -a interp <<<"${shebang#\#!}"
    if "${interp[@]}" -c 'import linodecli, boto3' 2>/dev/null; then
      printf '%s\n' "${interp[@]}"
      return
    fi
  fi
  for candidate in python3; do
    if "$candidate" -c 'import linodecli, boto3' 2>/dev/null; then
      echo "$candidate"
      return
    fi
  done
  die "no Python found that can import linodecli and boto3"
}

check_only=false
if [[ ${1:-} == --check ]]; then
  check_only=true
  shift
fi
[[ $# -eq 1 ]] || usage
album=$1
[[ $album =~ ^[0-9]{6}$ ]] || die "album must be YYYYMM, got '$album'"

repo_root=$(cd "$(dirname "$0")/.." && pwd)
url_file="$repo_root/photo-urls-$album.txt"
[[ -f $url_file ]] || die "missing $url_file"

for cmd in curl linode-cli sips; do
  command -v "$cmd" >/dev/null || die "$cmd not found"
done
[[ -n ${LINODE_TOKEN:-} ]] || die "LINODE_TOKEN is not set"
export LINODE_CLI_TOKEN="$LINODE_TOKEN"

tmp_root=${TMPDIR:-/tmp}
work=$(mktemp -d "${tmp_root%/}/publish-album.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/full" "$work/thumbs"

# Full-size URLs and their thumbnail URLs, from the URL file.
grep -v '^[[:space:]]*$' "$url_file" >"$work/urls.txt"
sed "s#/public/$album/#/public/$album/thumbs/#" "$work/urls.txt" >"$work/thumb-urls.txt"

if $check_only; then
  ok=true
  check_urls "photos" "$work/urls.txt" || ok=false
  check_urls "thumbnails" "$work/thumb-urls.txt" || ok=false
  $ok || die "some URLs are not public JPEGs"
  log "all $(wc -l <"$work/urls.txt" | tr -d ' ') photos and thumbnails are public"
  exit 0
fi

# 1. The URL file must list exactly the photos in the bucket. Keys are limited
#    to safe characters so they can be passed around without quoting issues.
sed "s#^$BASE_URL##" "$work/urls.txt" | sort >"$work/keys.txt"
if grep -vE "^public/$album/[A-Za-z0-9._-]+\.jpe?g$" "$work/keys.txt"; then
  die "the URLs above are not $BASE_URL""public/$album/<name>.jpg"
fi
[[ -z $(uniq -d "$work/keys.txt") ]] || die "duplicate URLs in $url_file"

log "listing $BUCKET/public/$album/"
linode-cli obj --cluster "$CLUSTER" ls --all-rows "$BUCKET/public/$album/" 2>/dev/null |
  awk -v p="^public/$album/[^/]+$" 'NF == 4 && $4 ~ p { print $4, $3 }' |
  sort >"$work/listing.txt"
if ! diff <(cut -d' ' -f1 "$work/listing.txt" | sort) "$work/keys.txt" >"$work/diff.txt"; then
  echo "< in bucket only, > in $url_file only:" >&2
  cat "$work/diff.txt" >&2
  die "bucket and URL file disagree"
fi
count=$(wc -l <"$work/keys.txt" | tr -d ' ')
log "$count photos found"

# 2. Make the originals public.
log "making $count photos public"
xargs -n 1 -P "$JOBS" linode-cli obj --cluster "$CLUSTER" setacl --acl-public "$BUCKET" \
  <"$work/keys.txt" >"$work/acl.log" 2>&1 || {
  cat "$work/acl.log" >&2
  die "setting ACLs failed"
}

# 3. Download the originals and check each one is complete.
log "downloading originals to $work/full"
xargs -n 1 -P "$JOBS" curl -sSf --retry 3 -m 600 --output-dir "$work/full" -O \
  <"$work/urls.txt" || die "download failed"
while read -r key size; do
  actual=$(stat -f %z "$work/full/${key##*/}")
  [[ $actual == "$size" ]] || die "${key##*/}: downloaded $actual bytes, expected $size"
done <"$work/listing.txt"

log "building thumbnails (${THUMB_SIZE}px, quality $THUMB_QUALITY)"
find "$work/full" -type f -name '*.jp*g' -print0 |
  xargs -0 -n 8 -P "$JOBS" bash -c \
    'sips -Z "$1" -s format jpeg -s formatOptions "$2" "${@:4}" --out "$3" >/dev/null' \
    sips "$THUMB_SIZE" "$THUMB_QUALITY" "$work/thumbs" || die "sips failed"
thumbs=$(find "$work/thumbs" -type f | wc -l | tr -d ' ')
[[ $thumbs -eq $count ]] || die "built $thumbs thumbnails for $count photos"

# 4. Upload the thumbnails, public and as image/jpeg.
log "uploading $count thumbnails to $BUCKET/public/$album/thumbs/"
py_lines=$(find_linode_python)
py=()
while IFS= read -r part; do py+=("$part"); done <<<"$py_lines"
"${py[@]}" -c "$PUT_JPEG_WRAPPER" obj --cluster "$CLUSTER" put --acl-public \
  "$work"/thumbs/*.jp*g "$BUCKET/public/$album/thumbs" >"$work/put.log" 2>&1 || {
  tail -20 "$work/put.log" >&2
  die "thumbnail upload failed"
}

# 5. Everything the album page loads must now be public.
ok=true
check_urls "photos" "$work/urls.txt" || ok=false
check_urls "thumbnails" "$work/thumb-urls.txt" || ok=false
$ok || die "some URLs are not public JPEGs"
log "done: $count photos and thumbnails are public"
