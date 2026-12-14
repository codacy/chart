#!/usr/bin/env bash
# Codacy data erasure, object storage (SH-76): erases the objects of deleted repositories and organizations. Runs after
# erase.sh plan (which lists them) and before erase.sh rows (which deletes the commits the analysis bucket's keys name),
# so a failure here stops the run before any row goes.
#
# objects.txt: one line per bucket and key layout. {o} stands for an organization id, {r} for a repository id, and the
# character after it ends the id (/ . or _), so 1/ never matches 10/:
#   sbom-bucket  {o}/{r}/      deletes <o>/ of a deleted organization, and <o>/<r>/ of a deleted repository
# Ids are found by listing one level at a time (S3 delimiter /), never the whole bucket.
# The analysis bucket's keys (commits/<id>, pullRequests/<id>) come from the plan, analysis-objects.txt.
#
# Settings (environment): DRY_RUN, S3_ENDPOINT, AWS_REGION, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, ANALYSIS_BUCKET,
# CONFIG (objects.txt), WORK (the plan).
set -euo pipefail

CONFIG=${CONFIG:-/etc/codacy-data-erasure}
WORK=${WORK:-/work}
DRY_RUN=${DRY_RUN:-true}
ANALYSIS_BUCKET=${ANALYSIS_BUCKET:-}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
fail() { log "STOPPED: $*" >&2; exit 1; }
is_true() { [ "${1:-}" = true ]; }
s3api() { aws --endpoint-url "$S3_ENDPOINT" s3api "$@"; }

[ -f "$WORK/plan.env" ] || fail "no plan in $WORK"
REPOSITORIES=$(sed -n 's/^REPOSITORIES=//p' "$WORK/plan.env")
ORGANIZATIONS=$(sed -n 's/^ORGANIZATIONS=//p' "$WORK/plan.env")
[[ "$REPOSITORIES" =~ ^[0-9,]*$ && "$ORGANIZATIONS" =~ ^[0-9,]*$ ]] || fail "the plan is malformed"
declare -A GONE=()
for id in ${REPOSITORIES//,/ }; do GONE[r$id]=1; done
for id in ${ORGANIZATIONS//,/ }; do GONE[o$id]=1; done
TOTAL=0

# delete_keys <bucket> <file of keys>: deletes them, 1000 per request (S3's limit)
delete_keys() {
  local bucket=$1 chunk errors
  rm -f "$WORK"/keys.??
  split -l 1000 "$2" "$WORK/keys."
  for chunk in "$WORK"/keys.??; do
    [ -e "$chunk" ] || continue
    # JSON strings: \ and " escaped
    printf '{"Quiet":true,"Objects":[%s]}' "$(sed -e 's/[\\"]/\\&/g' -e 's/.*/{"Key":"&"}/' "$chunk" | paste -sd, -)" >"$chunk.json"
    errors=$(s3api delete-objects --bucket "$bucket" --delete "file://$chunk.json" --query 'Errors[].[Key,Code]' --output text) ||
      fail "deleting from $bucket failed (above); the next run tries again"
    [ -z "$errors" ] || [ "$errors" = None ] || fail "$bucket: some objects weren't deleted: $errors"
  done
}

# Deletes (or, in a dry run, counts) every object whose key starts with the prefix: the exact keys, listed first. The
# prefix always ends in an id and its separator: never a whole bucket, or a folder of other ids
declare -A ERASED=()
erase_prefix() {
  local bucket=$1 prefix=$2 n
  [[ "$prefix" =~ [0-9][/._]$ ]] || fail "refusing to delete $bucket/$prefix: not an id's prefix"
  [ -z "${ERASED[$bucket/$prefix]:-}" ] || return 0
  ERASED[$bucket/$prefix]=1
  s3api list-objects-v2 --bucket "$bucket" --prefix "$prefix" --query 'Contents[].Key' --output text >"$WORK/keys.txt" ||
    fail "can't list $bucket/$prefix"
  tr '\t' '\n' <"$WORK/keys.txt" | { grep -v -x -e None -e '' || true; } >"$WORK/keys"
  n=$(wc -l <"$WORK/keys" | tr -d ' ')
  if is_true "$DRY_RUN"; then
    log "$bucket/$prefix: would delete $n objects"
  else
    delete_keys "$bucket" "$WORK/keys"
    log "$bucket/$prefix: deleted $n objects"
  fi
  TOTAL=$((TOTAL + n))
}

# The folders and objects one level below a prefix
list_level() {
  local args=(--bucket "$1" --delimiter / --output text) folders objects
  if [ -n "$2" ]; then args+=(--prefix "$2"); fi
  folders=$(s3api list-objects-v2 "${args[@]}" --query 'CommonPrefixes[].Prefix') || return 1
  objects=$(s3api list-objects-v2 "${args[@]}" --query 'Contents[].Key') || return 1
  printf '%s\n%s\n' "$folders" "$objects" | tr '\t' '\n' | { grep -v -x -e None -e '' || true; } | sort -u
}

# walk <bucket> <layout> <prefix>: finds the ids at the layout's first {o} or {r} below the prefix; erases a deleted
# one's objects, and goes one level down for the others when the layout continues
walk() {
  local bucket=$1 layout=$2 prefix=$3
  [[ "$layout" =~ ^([^{]*)\{([or])\}([/._])(.*)$ ]] || fail "objects.txt: bad layout $layout"
  local base="$prefix${BASH_REMATCH[1]}" kind=${BASH_REMATCH[2]} sep=${BASH_REMATCH[3]} rest=${BASH_REMATCH[4]}
  local entries entry tail id
  entries=$(list_level "$bucket" "$base") || fail "can't list $bucket/$base"
  while read -r entry; do
    tail=${entry#"$base"}
    [[ "$tail" =~ ^([0-9]+)([/._]) ]] && [ "${BASH_REMATCH[2]}" = "$sep" ] || continue
    id=${BASH_REMATCH[1]}
    if [ -n "${GONE[$kind$id]:-}" ]; then
      erase_prefix "$bucket" "$base$id$sep"
    elif [[ "$rest" == *"{"* && "$sep" == / && "$entry" == */ ]]; then
      walk "$bucket" "$rest" "$base$id$sep"
    fi
  done <<<"$entries"
}

# A bucket that isn't there (an external store without it) has nothing to erase; any other error stops the run
bucket_exists() {
  local out
  if out=$(s3api head-bucket --bucket "$1" 2>&1); then return 0; fi
  if grep -q -E '404|Not Found|NoSuchBucket' <<<"$out"; then
    log "$1: no such bucket, skipped"
    return 1
  fi
  fail "can't reach bucket $1: $out"
}

[ -n "$REPOSITORIES$ORGANIZATIONS" ] || { log "No deleted repositories or organizations: no objects to erase"; exit 0; }
log "$(is_true "$DRY_RUN" && echo 'Dry run, counting' || echo 'Erasing') the objects of deleted repositories and organizations"

while read -r bucket layout; do
  [[ -z "$bucket" || "$bucket" == \#* ]] && continue
  if bucket_exists "$bucket"; then walk "$bucket" "$layout" ""; fi
done <"$CONFIG/objects.txt"

# The analysis bucket: one object per commit and pull request of the deleted repositories
if [ -n "$ANALYSIS_BUCKET" ] && [ -s "$WORK/analysis-objects.txt" ] && bucket_exists "$ANALYSIS_BUCKET"; then
  if grep -v -x -E '(commits|pullRequests)/[0-9]+' "$WORK/analysis-objects.txt"; then fail "the plan's analysis object keys are malformed"; fi
  n=$(wc -l <"$WORK/analysis-objects.txt" | tr -d ' ')
  if is_true "$DRY_RUN"; then
    log "$ANALYSIS_BUCKET: would delete up to $n objects (one per commit and pull request, where they exist)"
  else
    delete_keys "$ANALYSIS_BUCKET" "$WORK/analysis-objects.txt"
    log "$ANALYSIS_BUCKET: deleted up to $n objects (one per commit and pull request, where they existed)"
  fi
fi

if is_true "$DRY_RUN"; then
  log "Dry run: would delete $TOTAL objects, besides the analysis bucket's. Nothing was deleted"
else
  log "Deleted $TOTAL objects, besides the analysis bucket's"
fi
