#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | ADD a range partition (additive only)
#
# partition_maintenance.sh - ADD a new RANGE partition (additive, reversible) to a named
# table on Oracle 19c & 23ai (EE; single_instance / Data Guard) by running
# sql/partition_maintenance.sql through the SQLcl saved connection dba_ai_conn (wallet)
# via connect_db.
#
# SCOPE = ADD partition ONLY. Adding a partition creates a new EMPTY segment ahead of
# incoming data; to reverse you simply DROP the still-empty partition. DROP / SPLIT /
# MERGE / EXCHANGE of partitions that hold data are DESTRUCTIVE / data-moving and are
# TIER 3 -> references/runbooks.md#partition-structural. The SQL refuses anything but
# ADD, refuses non-RANGE tables, and no-ops INTERVAL tables (Oracle auto-creates those).
#
# Idempotent: a partition that already exists (or an INTERVAL table) -> no-op.
# Dry-run is DEFAULT (previews the ALTER); --execute applies it.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   --owner OWNER        table owner (required)
#   --table TABLE        table name (required)
#   --name NAME          new partition name (required)
#   --high-value EXPR    VALUES LESS THAN (EXPR) expression, unquoted SQL (required)
#                        e.g. --high-value "TO_DATE('2026-08-01','YYYY-MM-DD')"
#   --execute            actually ADD (otherwise dry-run preview only)
#   --dry-run            force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="partition-maintenance"
TIER="T2"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
OWNER=""; TABLE=""; PNAME=""; HIGHVALUE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)             OWNER="${2:?}"; shift 2 ;;
    --table)             TABLE="${2:?}"; shift 2 ;;
    --name)              PNAME="${2:?}"; shift 2 ;;
    --high-value)        HIGHVALUE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "ADD range partition (additive) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$TABLE" ] || [ -z "$PNAME" ] || [ -z "$HIGHVALUE" ]; then
  echo "ERROR: --owner, --table, --name and --high-value are all required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$TABLE" || ! valid_ident "$PNAME"; then
  echo "ERROR: --owner/--table/--name must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
# Refuse structural keywords in --high-value (only an expression belongs here).
case "$(printf '%s' "$HIGHVALUE" | tr '[:lower:]' '[:upper:]')" in
  *SPLIT*|*MERGE*|*DROP*|*EXCHANGE*|*";"*)
    echo "ERROR: --high-value must be a VALUES-LESS-THAN expression only." >&2
    echo "       SPLIT/MERGE/DROP/EXCHANGE are structural -> references/runbooks.md#partition-structural" >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "structural keyword in --high-value rejected"
    exit "$EX_USAGE" ;;
esac

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: ALTER TABLE \"$OWNER\".\"$TABLE\" ADD PARTITION \"$PNAME\" VALUES LESS THAN ($HIGHVALUE) -----" >&2
  echo "(no-op if the partition already exists or the table is INTERVAL-partitioned)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER" table="$TABLE" name="$PNAME" -- "dry-run preview; --execute to add partition"
  exit "$EX_OK"
fi

# Precheck: table is partitioned. (The SQL refuses non-RANGE and no-ops INTERVAL.)
pt_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'FOUND='||COUNT(*) FROM dba_part_tables WHERE owner=UPPER('$OWNER') AND table_name=UPPER('$TABLE');" \
    | grep -Eq 'FOUND=[1-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "table $OWNER.$TABLE is partitioned" -- pt_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" table="$TABLE" name="$PNAME" -- "adding range partition"

if ! connect_db "$SKILL" "$TASK" "DEFINE PT_OWNER=$OWNER
DEFINE PT_TABLE=$TABLE
DEFINE PT_NAME=$PNAME
DEFINE PT_HIGHVALUE=$HIGHVALUE
@$SQL_DIR/partition_maintenance.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "partition_maintenance.sql failed (non-RANGE/structural? -> #partition-structural)"
  exit "$EX_GENERAL"
fi

# Postcheck: the named partition now exists.
pt_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'FOUND='||COUNT(*) FROM dba_tab_partitions WHERE table_owner=UPPER('$OWNER') AND table_name=UPPER('$TABLE') AND partition_name=UPPER('$PNAME');" \
    | grep -Eq 'FOUND=[1-9]'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "partition $PNAME present" -- pt_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false partition_added 1
log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" table="$TABLE" name="$PNAME" -- "partition add complete"
exit "$EX_OK"
