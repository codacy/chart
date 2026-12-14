#!/usr/bin/env bash
# Codacy data erasure (SH-76): erases what deleted repositories and organizations leave behind in Codacy's databases.
#
# Deleting an organization or a repository removes its "Teams_Organization" or "Project" row from accounts at once, and
# the services that listen for the deletion clean their own data. Everything else stays: commits, results, metrics.
# This job deletes it, every night, for every id that accounts no longer has.
#
#   erase.sh plan   reads accounts, checks it can be trusted, and writes the plan to $WORK: the repositories and
#                   organizations to erase, and the object keys of their analyses (for erase-objects.sh)
#   erase.sh rows   deletes their rows in every database, following tables.txt, until done or out of time
#   erase.sh all    plan, then rows (without object storage)
#
# An id counts as deleted when accounts allocated it (it isn't above the id sequence or the highest id in the table) and
# no longer has it. Nothing here deletes a row of an id accounts still has: the rows step reads accounts again first.
#
# Settings (environment):
#   DRY_RUN=true            count what would be deleted and delete nothing (every session is read-only)
#   MAX_RUN_MINUTES=120     start no new deletion after this long (counted from the plan); the next run continues
#   BATCH_ROWS=5000         rows per DELETE
#   COMMIT_BATCH=500        commits per batch (see tables.txt)
#   ALLOW_MASS_ERASURE=false  see guard_mass_erasure
#   OBJECTS=false           the plan also lists the analysis bucket's keys of the deleted repositories
#   STATEMENT_TIMEOUT=15min, LOCK_TIMEOUT=10s
#   CONFIG                  holds databases.txt ("name host port database user" per line) and tables.txt
#   WORK                    where the plan goes
# Each database's password comes from PW_<name>.
set -euo pipefail

CONFIG=${CONFIG:-/etc/codacy-data-erasure}
WORK=${WORK:-/work}
DRY_RUN=${DRY_RUN:-true}
MAX_RUN_MINUTES=${MAX_RUN_MINUTES:-120}
BATCH_ROWS=${BATCH_ROWS:-5000}
COMMIT_BATCH=${COMMIT_BATCH:-500}
ALLOW_MASS_ERASURE=${ALLOW_MASS_ERASURE:-false}
OBJECTS=${OBJECTS:-false}
STATEMENT_TIMEOUT=${STATEMENT_TIMEOUT:-15min}
LOCK_TIMEOUT=${LOCK_TIMEOUT:-10s}
# More missing ids than this means the id sequence jumped, not that this many were deleted
MAX_MISSING_IDS=${MAX_MISSING_IDS:-100000}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
fail() { log "STOPPED: $*" >&2; exit 1; }
is_true() { [ "${1:-}" = true ]; }

# ---- databases ----

declare -A DB_HOST=() DB_PORT=() DB_NAME=() DB_USER=()
load_databases() {
  local name host port database user
  while read -r name host port database user; do
    [[ -z "$name" || "$name" == \#* ]] && continue
    DB_HOST[$name]=$host DB_PORT[$name]=$port DB_NAME[$name]=$database DB_USER[$name]=$user
  done <"$CONFIG/databases.txt"
}
has_db() { [ -n "${DB_HOST[$1]:-}" ]; }

# sql <database> <statements>: runs them in one session and prints the result rows (unaligned, |-separated). Sessions
# give up on locks quickly instead of making the services wait, and are read-only in a dry run.
sql() {
  local name=$1 password_var="PW_$1" settings
  settings="SET statement_timeout = '$STATEMENT_TIMEOUT'; SET lock_timeout = '$LOCK_TIMEOUT'; SET application_name = 'codacy-data-erasure';"
  is_true "$DRY_RUN" && settings="$settings SET default_transaction_read_only = on;"
  printf '%s\n%s\n' "$settings" "$2" |
    PGPASSWORD="${!password_var:-}" PGCONNECT_TIMEOUT=15 psql -X -q -w -v ON_ERROR_STOP=1 -t -A -F '|' \
      -h "${DB_HOST[$name]}" -p "${DB_PORT[$name]}" -U "${DB_USER[$name]}" -d "${DB_NAME[$name]}" -f -
}

# ---- id lists ("1,2,3") ----

# For the logs: 1,2,3,5 -> 1-3,5
ranges() {
  [ -z "$1" ] && { echo none; return; }
  tr ',' '\n' <<<"$1" | awk 'NR == 1 { s = p = $1; next } $1 == p + 1 { p = $1; next }
    { printf "%s%s,", s, (s == p ? "" : "-" p); s = p = $1 } END { printf "%s%s\n", s, (s == p ? "" : "-" p) }'
}
count_ids() { [ -z "$1" ] && echo 0 || tr ',' '\n' <<<"$1" | wc -l | tr -d ' '; }
# without <list> <ids to remove>
without() { comm -23 <(tr ',' '\n' <<<"$1" | sort) <(tr ',' '\n' <<<"$2" | sort) | sort -n | paste -sd, -; }
array() { printf "'{%s}'::bigint[]" "$1"; }

# ---- guards ----

# accounts must answer, and hold repositories and organizations: an empty or wrong database would make every id look
# deleted
guard_accounts() {
  local counts
  counts=$(sql accounts 'SELECT (SELECT count(*) FROM "Project"), (SELECT count(*) FROM "Teams_Organization")') ||
    fail "can't read the accounts database (${DB_NAME[accounts]} on ${DB_HOST[accounts]}). Nothing was erased"
  IFS='|' read -r N_REPOSITORIES N_ORGANIZATIONS <<<"$counts"
  if [ "${N_REPOSITORIES:-0}" -eq 0 ] || [ "${N_ORGANIZATIONS:-0}" -eq 0 ]; then
    fail "accounts (${DB_NAME[accounts]} on ${DB_HOST[accounts]}) has ${N_REPOSITORIES:-0} repositories and ${N_ORGANIZATIONS:-0} organizations: is it the right database? Nothing was erased"
  fi
}

# The ids accounts allocated (up to its id sequence, or the highest id if that's higher) and no longer has
missing_ids() {
  local table=$1 ids
  ids=$(sql accounts "
    WITH top AS (
      SELECT greatest(coalesce(max(id), 0), coalesce(pg_sequence_last_value(pg_get_serial_sequence('$table', 'id')), 0)) AS id
      FROM $table)
    SELECT coalesce(string_agg(i::text, ',' ORDER BY i), '') FROM top, generate_series(1, top.id) i
    WHERE NOT EXISTS (SELECT 1 FROM $table x WHERE x.id = i)") || fail "can't read $table in accounts. Nothing was erased"
  [ "$(count_ids "$ids")" -le "$MAX_MISSING_IDS" ] ||
    fail "$(count_ids "$ids") ids are missing from $table, more than $MAX_MISSING_IDS: its id sequence may have jumped. Nothing was erased"
  echo "$ids"
}

# Erasing more repositories than remain, all at once, looks like a wrong accounts database (a restored copy, another
# install's) rather than deletions. It needs ALLOW_MASS_ERASURE=true for that run.
guard_mass_erasure() {
  local with_data
  [ -z "$REPOSITORIES" ] && return 0
  with_data=$(sql analysis "SELECT count(*) FROM unnest($(array "$REPOSITORIES")) r(id)
    WHERE EXISTS (SELECT 1 FROM \"Commit\" c WHERE c.\"projectId\" = r.id)
       OR EXISTS (SELECT 1 FROM \"ProjectPattern\" p WHERE p.\"projectId\" = r.id)") ||
    fail "can't read the analysis database. Nothing was erased"
  if [ "$with_data" -gt 10 ] && [ "$with_data" -gt "$N_REPOSITORIES" ] && ! is_true "$ALLOW_MASS_ERASURE"; then
    fail "$with_data deleted repositories still have data and only $N_REPOSITORIES remain: if most repositories were really deleted, run once with dataErasure.allowMassErasure: true. Nothing was erased"
  fi
  log "Deleted repositories that still have analysis data: $with_data (repositories in accounts: $N_REPOSITORIES)"
}

# ---- plan ----

plan() {
  local started
  started=$(date +%s)
  has_db accounts && has_db analysis || fail "the accounts and analysis databases must be configured"
  guard_accounts
  REPOSITORIES=$(missing_ids '"Project"') || exit 1
  ORGANIZATIONS=$(missing_ids '"Teams_Organization"') || exit 1
  log "Repositories no longer in accounts: $(ranges "$REPOSITORIES") ($(count_ids "$REPOSITORIES"))"
  log "Organizations no longer in accounts: $(ranges "$ORGANIZATIONS") ($(count_ids "$ORGANIZATIONS"))"
  guard_mass_erasure
  mkdir -p "$WORK"
  printf 'STARTED=%s\nREPOSITORIES=%s\nORGANIZATIONS=%s\n' "$started" "$REPOSITORIES" "$ORGANIZATIONS" >"$WORK/plan.env"
  # The analysis bucket keys its objects by commit and pull request ids, which the rows step deletes: list them first
  if is_true "$OBJECTS"; then
    sql analysis "
      SELECT 'commits/' || id FROM \"Commit\" WHERE \"projectId\" = ANY($(array "$REPOSITORIES"))
      UNION ALL
      SELECT 'pullRequests/' || id FROM \"PullRequest\" WHERE \"projectId\" = ANY($(array "$REPOSITORIES"))" \
      >"$WORK/analysis-objects.txt" || fail "can't list the deleted repositories' commits. Nothing was erased"
    log "Analysis objects of deleted repositories to erase: $(wc -l <"$WORK/analysis-objects.txt" | tr -d ' ')"
  fi
}

read_plan() {
  [ -f "$WORK/plan.env" ] || fail "no plan in $WORK"
  STARTED=$(sed -n 's/^STARTED=//p' "$WORK/plan.env")
  REPOSITORIES=$(sed -n 's/^REPOSITORIES=//p' "$WORK/plan.env")
  ORGANIZATIONS=$(sed -n 's/^ORGANIZATIONS=//p' "$WORK/plan.env")
  [[ "$STARTED" =~ ^[0-9]+$ && "$REPOSITORIES" =~ ^[0-9,]*$ && "$ORGANIZATIONS" =~ ^[0-9,]*$ ]] || fail "the plan is malformed"
}

# ---- tables.txt ----

L_DB=() L_TABLE=() L_HOW=() L_COND=() L_COUNT=() L_LEAVES=()
load_tables() {
  local database table how condition
  while read -r database table how condition; do
    [[ -z "$database" || "$database" == \#* ]] && continue
    [[ "$how" == batches || "$how" == partitions ]] || fail "tables.txt: $database $table: how must be batches or partitions"
    [ -n "$condition" ] || fail "tables.txt: $database $table: no condition"
    L_DB+=("$database") L_TABLE+=("$table") L_HOW+=("$how") L_COND+=("$condition") L_COUNT+=(0) L_LEAVES+=("")
  done <"$CONFIG/tables.txt"
}

# The condition with the ids in place of :repositories, :organizations and :commits
bind() {
  local condition=$1 commits=${2:-}
  condition=${condition//:repositories/$(array "$REPOSITORIES")}
  condition=${condition//:organizations/$(array "$ORGANIZATIONS")}
  condition=${condition//:commits/$(array "$commits")}
  echo "$condition"
}

# The tables that hold a table's rows: itself, or its partitions and child tables. Each line: name|may delete
leaves() {
  sql "$1" "
    WITH RECURSIVE tree(rel) AS (
      SELECT '$2'::regclass
      UNION ALL
      SELECT i.inhrelid::regclass FROM pg_inherits i JOIN tree ON i.inhparent = tree.rel)
    SELECT tree.rel::text, has_table_privilege(tree.rel, 'DELETE')
    FROM tree JOIN pg_class c ON c.oid = tree.rel WHERE c.relkind = 'r' ORDER BY 1"
}

# Every line must match the database before anything is deleted: a table or column that isn't there (a service's
# schema changed) stops the run. Keeps each line's tables (L_LEAVES) for the deletions
preflight() {
  local i leaf_rows leaf allowed skipped=""
  for i in "${!L_DB[@]}"; do
    if ! has_db "${L_DB[$i]}"; then
      [[ " $skipped " == *" ${L_DB[$i]} "* ]] || skipped="$skipped ${L_DB[$i]}"
      continue
    fi
    leaf_rows=$(leaves "${L_DB[$i]}" "${L_TABLE[$i]}") ||
      fail "${L_DB[$i]} ${L_TABLE[$i]}: the table isn't there (tables.txt doesn't match this version's schema). Nothing was erased"
    sql "${L_DB[$i]}" "EXPLAIN SELECT 1 FROM ${L_TABLE[$i]} AS t WHERE $(bind "${L_COND[$i]}")" >/dev/null ||
      fail "${L_DB[$i]} ${L_TABLE[$i]}: the condition doesn't match the table (tables.txt doesn't match this version's schema). Nothing was erased"
    if ! is_true "$DRY_RUN"; then
      while IFS='|' read -r leaf allowed; do
        [ "$allowed" = t ] || fail "${L_DB[$i]}: ${DB_USER[${L_DB[$i]}]} may not delete from $leaf. Nothing was erased"
      done <<<"$leaf_rows"
    fi
    L_LEAVES[$i]=$(cut -d'|' -f1 <<<"$leaf_rows")
  done
  [ -z "$skipped" ] || log "Not in this install, skipped:$skipped"
  log "Checked ${#L_DB[@]} tables.txt lines against the databases"
}

# ---- deleting ----

out_of_time() { [ "$(date +%s)" -ge "$DEADLINE" ]; }

stop_for_time() {
  log "Time is up (dataErasure.maxRunMinutes: $MAX_RUN_MINUTES): the next run continues from here"
  summary
  exit 0
}

# One line of tables.txt, with its condition bound: counts or deletes its rows in each of its tables
run_line() {
  local i=$1 condition=$2 db=${L_DB[$1]} leaf n
  while read -r leaf; do
    [ -n "$leaf" ] || continue
    if is_true "$DRY_RUN"; then
      n=$(sql "$db" "SELECT count(*) FROM ONLY $leaf AS t WHERE $condition") || fail "$db $leaf: counting failed (above)"
      L_COUNT[$i]=$((L_COUNT[$i] + n))
    elif [ "${L_HOW[$i]}" = partitions ]; then
      # One statement per partition: these tables have no index for the condition, so batches would scan again each time
      if out_of_time; then stop_for_time; fi
      n=$(sql "$db" "WITH d AS (DELETE FROM ONLY $leaf AS t WHERE $condition RETURNING 1) SELECT count(*) FROM d") ||
        fail "$db $leaf: the deletion failed (above); the next run tries again"
      L_COUNT[$i]=$((L_COUNT[$i] + n))
    else
      # A few thousand rows per statement, each its own transaction, until a statement finds fewer
      n=$BATCH_ROWS
      while [ "$n" -ge "$BATCH_ROWS" ]; do
        if out_of_time; then stop_for_time; fi
        n=$(sql "$db" "WITH d AS (DELETE FROM ONLY $leaf WHERE ctid = ANY(ARRAY(
                SELECT t.ctid FROM ONLY $leaf AS t WHERE $condition LIMIT $BATCH_ROWS)) RETURNING 1)
              SELECT count(*) FROM d") || fail "$db $leaf: the deletion failed (above); the next run tries again"
        L_COUNT[$i]=$((L_COUNT[$i] + n))
      done
    fi
  done <<<"${L_LEAVES[$i]}"
}

report_line() {
  [ "${L_COUNT[$1]}" -gt 0 ] || return 0
  log "$(printf '%-18s %-40s %s %s rows' "${L_DB[$1]}" "${L_TABLE[$1]}" "$(is_true "$DRY_RUN" && echo 'would delete' || echo deleted)" "${L_COUNT[$1]}")"
}

# Consecutive :commits lines, for each batch of the deleted repositories' commits, oldest first
run_commit_block() {
  local first=$1 last=$2 cursor=0 commits i batches=0
  while :; do
    if out_of_time; then stop_for_time; fi
    commits=$(sql analysis "SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') FROM (
        SELECT id FROM \"Commit\" WHERE \"projectId\" = ANY($(array "$REPOSITORIES")) AND id > $cursor ORDER BY id LIMIT $COMMIT_BATCH) c") ||
      fail "analysis: can't read the deleted repositories' commits"
    [ -n "$commits" ] || break
    for ((i = first; i <= last; i++)); do
      if has_db "${L_DB[$i]}"; then run_line "$i" "$(bind "${L_COND[$i]}" "$commits")"; fi
    done
    cursor=${commits##*,}
    batches=$((batches + 1))
  done
  log "Commits of deleted repositories: $batches batches of up to $COMMIT_BATCH"
  for ((i = first; i <= last; i++)); do report_line "$i"; done
}

summary() {
  local i total=0 tables=0
  for i in "${!L_COUNT[@]}"; do
    if [ "${L_COUNT[$i]}" -gt 0 ]; then total=$((total + L_COUNT[$i])) tables=$((tables + 1)); fi
  done
  if is_true "$DRY_RUN"; then
    # Approximate: a row can match two lines, and lines whose condition depends on an earlier deletion count before it
    log "Dry run: about $total rows match $tables tables.txt lines (rows that cascade from them not counted). Nothing was deleted"
  else
    log "Deleted $total rows from $tables tables.txt lines (rows that cascade from them not counted)"
  fi
}

rows() {
  local i j
  read_plan
  DEADLINE=$((STARTED + MAX_RUN_MINUTES * 60))
  has_db accounts && has_db analysis || fail "the accounts and analysis databases must be configured"
  # accounts again: still trustworthy, and an id it has now is left alone (never expected: ids aren't reused)
  guard_accounts
  local back
  back=$(sql accounts "SELECT coalesce(string_agg(id::text, ','), '') FROM \"Project\" WHERE id = ANY($(array "$REPOSITORIES"))") ||
    fail "can't read accounts. Nothing was erased"
  [ -z "$back" ] || { log "WARNING: repositories $(ranges "$back") are in accounts again: left alone"; REPOSITORIES=$(without "$REPOSITORIES" "$back"); }
  back=$(sql accounts "SELECT coalesce(string_agg(id::text, ','), '') FROM \"Teams_Organization\" WHERE id = ANY($(array "$ORGANIZATIONS"))") ||
    fail "can't read accounts. Nothing was erased"
  [ -z "$back" ] || { log "WARNING: organizations $(ranges "$back") are in accounts again: left alone"; ORGANIZATIONS=$(without "$ORGANIZATIONS" "$back"); }
  if [ -z "$REPOSITORIES$ORGANIZATIONS" ]; then
    log "No deleted repositories or organizations: nothing to erase"
    return 0
  fi
  log "$(is_true "$DRY_RUN" && echo 'Dry run, counting' || echo 'Erasing') the rows of repositories $(ranges "$REPOSITORIES") and organizations $(ranges "$ORGANIZATIONS")"

  load_tables
  preflight
  i=0
  while [ "$i" -lt "${#L_DB[@]}" ]; do
    if [[ "${L_COND[$i]}" == *:commits* ]]; then
      j=$i
      while [ $((j + 1)) -lt "${#L_DB[@]}" ] && [[ "${L_COND[$((j + 1))]}" == *:commits* ]]; do j=$((j + 1)); done
      run_commit_block "$i" "$j"
      i=$((j + 1))
      continue
    fi
    if has_db "${L_DB[$i]}"; then
      run_line "$i" "$(bind "${L_COND[$i]}")"
      report_line "$i"
    fi
    i=$((i + 1))
  done
  summary
}

load_databases
case "${1:-}" in
  plan) plan ;;
  rows) rows ;;
  all) OBJECTS=false plan && rows ;;
  *) echo "usage: $0 plan|rows|all" >&2; exit 2 ;;
esac
