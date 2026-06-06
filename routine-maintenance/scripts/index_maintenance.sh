#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | COALESCE or ONLINE REBUILD a single non-partitioned index
#
# index_maintenance.sh - COALESCE or ONLINE REBUILD one named, non-partitioned index on
# Oracle 19c & 23ai (EE; single_instance / Data Guard) by running
# sql/index_maintenance.sql through the SQLcl saved connection dba_ai_conn (wallet) via
# connect_db.
#
# WHY T2 (reversible / low-blast-radius):
#   * COALESCE merges adjacent free leaf blocks in place - fully online, no segment move.
#   * REBUILD is ALWAYS issued ONLINE so concurrent DML is never blocked; the old index
#     stays usable until the atomic swap. The index definition is structurally unchanged.
# DROP / make-unusable / partition-level rebuild are STRUCTURAL (T3) -> the SQL refuses
# a partitioned index and points to references/runbooks.md#index-structural.
#
# Idempotent: COALESCE on an already-compact index is a harmless no-op; REBUILD re-runs
# safely. Dry-run is DEFAULT (previews the ALTER); --execute applies it.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   --owner OWNER    schema owning the index (required)
#   --name NAME      index name (required)
#   --action coalesce|rebuild   default coalesce (lowest impact)
#   --parallel N     parallel degree for rebuild (default 1)
#   --execute        actually act (otherwise dry-run preview only)
#   --dry-run        force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="index-maintenance"
TIER="T2"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
OWNER=""; NAME=""; ACTION="coalesce"; PARALLEL="1"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)             OWNER="${2:?}"; shift 2 ;;
    --name)              NAME="${2:?}"; shift 2 ;;
    --action)            ACTION="${2:?}"; shift 2 ;;
    --parallel)          PARALLEL="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "index coalesce / ONLINE rebuild ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$NAME" ]; then
  echo "ERROR: --owner and --name are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$NAME"; then
  echo "ERROR: --owner/--name must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
ACTION="$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')"
case "$ACTION" in coalesce|rebuild) : ;; *) echo "ERROR: --action must be coalesce|rebuild." >&2; exit "$EX_USAGE" ;; esac
case "$PARALLEL" in *[!0-9]*) echo "ERROR: --parallel must be a positive integer." >&2; exit "$EX_USAGE" ;; esac

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$ACTION" = "coalesce" ]; then
    echo "----- [dry-run] would run: ALTER INDEX \"$OWNER\".\"$NAME\" COALESCE -----" >&2
  else
    echo "----- [dry-run] would run: ALTER INDEX \"$OWNER\".\"$NAME\" REBUILD ONLINE PARALLEL $PARALLEL (then NOPARALLEL) -----" >&2
  fi
  echo "(refuses partitioned indexes -> references/runbooks.md#index-structural; idempotent)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER" name="$NAME" action="$ACTION" parallel="$PARALLEL" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: index exists. (The SQL itself also refuses a partitioned index.)
idx_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'FOUND='||COUNT(*) FROM dba_indexes WHERE owner=UPPER('$OWNER') AND index_name=UPPER('$NAME');" \
    | grep -Eq 'FOUND=[1-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "index $OWNER.$NAME exists" -- idx_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" action="$ACTION" parallel="$PARALLEL" -- "starting index $ACTION"

if ! connect_db "$SKILL" "$TASK" "DEFINE IDX_OWNER=$OWNER
DEFINE IDX_NAME=$NAME
DEFINE IDX_ACTION=$ACTION
DEFINE IDX_PARALLEL=$PARALLEL
@$SQL_DIR/index_maintenance.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "index_maintenance.sql failed (partitioned? -> #index-structural)"
  exit "$EX_GENERAL"
fi

# Postcheck: index is VALID/USABLE.
idx_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'STATUS='||status FROM dba_indexes WHERE owner=UPPER('$OWNER') AND index_name=UPPER('$NAME');" \
    | grep -Eqi 'STATUS=(VALID|USABLE|N/A)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "index $OWNER.$NAME is VALID/USABLE" -- idx_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false index_action_done 1
log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" action="$ACTION" -- "index maintenance complete"
exit "$EX_OK"
