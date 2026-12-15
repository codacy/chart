#!/bin/sh
# Widens 32-bit id columns to bigint (SH-44). columns.txt says which and why; the pre-upgrade hook
# templates/upgrade/bigint-ids.yaml runs this before every upgrade. It only changes what is still 32-bit: a database
# where someone widened a column by hand gets only the rest, and once everything is widened a run changes nothing.
#
# For each "database table column" line in columns.txt:
#   1. The column, if it's still integer: ALTER TABLE ... ALTER COLUMN ... TYPE bigint. PostgreSQL rewrites the table
#      and its indexes under an exclusive lock, so nothing reads or writes that table until it's done, and the rewrite
#      needs free disk space about the size of the table and its indexes.
#   2. The sequence that numbers it, if it's still integer or capped at 2,147,483,647: AS bigint, NO MAXVALUE.
#   3. ANALYZE the table, since the rewrite drops the column's statistics.
# Each table is one transaction: a failure leaves the tables already done widened, and the next run carries on from
# there. A table or column that doesn't exist is skipped.
#
# Environment: DIR (where columns.txt and databases.txt are), LOCK_TIMEOUT (how long to wait for a table's lock before
# trying again), LOCK_ATTEMPTS, and PW_<database> for each database's password (never printed).
set -eu

DIR=${DIR:-/config}
LOCK_TIMEOUT=${LOCK_TIMEOUT:-30s}
LOCK_ATTEMPTS=${LOCK_ATTEMPTS:-10}

q() { psql -X -q -t -A -v ON_ERROR_STOP=1 "$@"; }
ident() { echo "$1" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; }

# Points psql at one database of databases.txt ("name host port database user").
connect() {
  name=$1
  set -- $(awk -v n="$name" '$1 == n { print; exit }' "$DIR/databases.txt")
  [ $# -eq 5 ] || { echo "widen: no connection settings for the $name database" >&2; return 1; }
  export PGHOST="$2" PGPORT="$3" PGDATABASE="$4" PGUSER="$5"
  PGPASSWORD=$(printenv "PW_$name" || true)
  export PGPASSWORD
  until pg_isready -q -t 5; do echo "waiting for $PGHOST:$PGPORT..."; sleep 5; done
}

# One line for a column: type|sequence|sequence needs widening (yes/no)|table size|rows. The type is "-" when the
# table or the column doesn't exist, the sequence "-" when the column has none.
state() {
  q -F '|' -v t="$1" -v c="$2" <<'SQL'
select coalesce(format_type(a.atttypid, a.atttypmod), '-'),
       coalesce(seq.oid::regclass::text, '-'),
       case when s.sequence_name is null then 'no'
            when s.data_type in ('smallint', 'integer') or s.maximum_value::numeric <= 2147483647 then 'yes'
            else 'no' end,
       pg_size_pretty(coalesce(pg_total_relation_size(r.oid), 0)),
       coalesce(greatest(r.reltuples, 0)::bigint, 0)
from (select to_regclass(format('public.%I', :'t')) as oid) t
left join pg_class r on r.oid = t.oid
left join pg_attribute a on a.attrelid = r.oid and a.attname = :'c' and a.attnum > 0 and not a.attisdropped
left join lateral (
  -- the sequence the column owns (serial, identity), or else the one its default draws from
  select d.objid as oid from pg_depend d join pg_class sq on sq.oid = d.objid and sq.relkind = 'S'
   where d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
     and d.refobjid = r.oid and d.refobjsubid = a.attnum
  union all
  select d.refobjid from pg_attrdef ad
    join pg_depend d on d.classid = 'pg_attrdef'::regclass and d.objid = ad.oid and d.refclassid = 'pg_class'::regclass
    join pg_class sq on sq.oid = d.refobjid and sq.relkind = 'S'
   where ad.adrelid = r.oid and ad.adnum = a.attnum
  limit 1) seq on true
left join information_schema.sequences s
  on to_regclass(format('%I.%I', s.sequence_schema, s.sequence_name)) = seq.oid;
SQL
}

# Integer columns with a declared foreign key to table.column: they'd overflow once the ids pass 2,147,483,647.
integer_references() {
  q -F '.' -v t="$1" -v c="$2" <<'SQL'
select c.conrelid::regclass::text, a.attname
from pg_constraint c
join pg_attribute ref on ref.attrelid = c.confrelid and ref.attnum = any(c.confkey) and ref.attname = :'c'
join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[array_position(c.confkey, ref.attnum)]
where c.contype = 'f' and c.confrelid = to_regclass(format('public.%I', :'t')) and a.atttypid = 'int4'::regtype;
SQL
}

widened=0
started=$(date +%s)
databases=$(awk '!/^[[:space:]]*(#|$)/ && !seen[$1]++ { print $1 }' "$DIR/columns.txt")
for db in $databases; do
  connect "$db"
  version=$(q -c 'show server_version_num')
  echo "$db database ($PGHOST:$PGPORT, PostgreSQL $(q -c 'show server_version'))"

  # The plan first, so the log shows the work ahead before any table is locked
  todo=""
  while read -r table column; do
    [ -n "$table" ] || continue
    ident "$table" && ident "$column" || { echo "widen: bad line in columns.txt: $db $table $column" >&2; exit 1; }
    IFS='|' read -r type seq seq_todo size rows <<EOF
$(state "$table" "$column")
EOF
    case "$type" in
      -) echo "  $table.$column: not in this database, skipped" ;;
      integer) echo "  $table.$column: integer, to widen ($rows rows, $size with its indexes)"; todo="$todo $table.$column" ;;
      bigint)
        if [ "$seq_todo" = yes ]; then
          echo "  $table.$column: bigint, its sequence $seq to widen"; todo="$todo $table.$column"
        else
          echo "  $table.$column: bigint already"
        fi ;;
      *) echo "  $table.$column: $type, not integer: left as it is" ;;
    esac
  done <<EOF
$(awk -v d="$db" '$1 == d { print $2, $3 }' "$DIR/columns.txt")
EOF
  [ -n "$todo" ] || { echo "  nothing to widen"; continue; }

  for item in $todo; do
    table=${item%%.*} column=${item#*.}
    IFS='|' read -r type seq seq_todo size rows <<EOF
$(state "$table" "$column")
EOF
    sql="BEGIN; SET LOCAL lock_timeout = '$LOCK_TIMEOUT';"
    [ "$type" != integer ] || sql="$sql ALTER TABLE public.\"$table\" ALTER COLUMN \"$column\" TYPE bigint;"
    if [ "$seq_todo" = yes ]; then
      if [ "$version" -ge 100000 ]; then
        sql="$sql ALTER SEQUENCE $seq AS bigint NO MAXVALUE;"
      else
        sql="$sql ALTER SEQUENCE $seq NO MAXVALUE;"
      fi
    fi
    sql="$sql COMMIT;"

    attempt=1
    while :; do
      t0=$(date +%s)
      if out=$(echo "$sql" | q 2>&1); then break; fi
      case "$out" in
        *"lock timeout"*)
          if [ "$attempt" -ge "$LOCK_ATTEMPTS" ]; then
            echo "widen: $table is still in use after $LOCK_ATTEMPTS tries of $LOCK_TIMEOUT each. Upgrade again when Codacy is" \
              "less busy, or stop Codacy's services first. To upgrade without widening now, set upgrade.bigintIds to false" >&2
            exit 1
          fi
          echo "  $table: in use, trying again ($attempt of $LOCK_ATTEMPTS)"
          attempt=$((attempt + 1)); sleep 5 ;;
        *) echo "widen: $table.$column failed: $out" >&2; exit 1 ;;
      esac
    done
    q -c "ANALYZE public.\"$table\""
    echo "  $table.$column: widened in $(( $(date +%s) - t0 ))s"
    widened=$((widened + 1))

    refs=$(integer_references "$table" "$column")
    [ -z "$refs" ] || echo "  warning: integer columns refer to $table.$column, left as they are:" $refs
  done
done
echo "widened $widened columns or sequences in $(( $(date +%s) - started ))s"
