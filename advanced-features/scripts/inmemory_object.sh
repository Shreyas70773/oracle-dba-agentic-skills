#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; enable/disable=T2 (--dry-run default ; --execute to act)
#
# Database In-Memory configuration (L3) -- the SAFE, REVERSIBLE per-object part.
# Sets/clears the per-table INMEMORY attribute (+ compression level + population
# priority). Marking a table INMEMORY is fully reversible (NO INMEMORY) and does not
# block DML. Database In-Memory requires the Database In-Memory option license.
#
# The IM column-store SIZING (INMEMORY_SIZE / SGA growth, which needs an instance
# restart) is structural/HA-impacting and TIER 3 -> references/runbooks.md#inmemory-pool
# (never self-executes). This wrapper's precheck WARNS if INMEMORY_SIZE = 0 (no IM pool):
# the attribute is accepted but the object is never populated.
#
# Subcommands:
#   report                                          (T1) read-only IM pool + population status
#   enable  --owner O --table T [--level L] [--priority P]   (T2) ALTER TABLE ... INMEMORY ...
#   disable --owner O --table T                              (T2) ALTER TABLE ... NO INMEMORY
#     level   : MEMCOMPRESS_DML|MEMCOMPRESS_QUERY|MEMCOMPRESS_QUERY_HIGH|
#               MEMCOMPRESS_CAPACITY_LOW|MEMCOMPRESS_CAPACITY_HIGH (default MEMCOMPRESS_QUERY)
#     priority: NONE|LOW|MEDIUM|HIGH|CRITICAL (default NONE)
#
# Idempotent: enable on already-INMEMORY table -> no-op; disable on non-INMEMORY -> no-op.
#
# Usage:
#   inmemory_object.sh report
#   inmemory_object.sh enable  --owner SALES --table FACT_SALES --level MEMCOMPRESS_QUERY --priority HIGH [--execute]
#   inmemory_object.sh disable --owner SALES --table FACT_SALES [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="advanced-features"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  report|enable|disable) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected report|enable|disable)." >&2; usage; exit "$EX_USAGE" ;;
esac

# ============================ REPORT (T1) =================================
if [ "$SUBCMD" = "report" ]; then
  TIER="T1"; TASK="inmemory-report-l1"
  SQL_FILE="$SQL_DIR/inmemory_report.sql"
  print_banner "$TIER" OBSERVE "read-only In-Memory pool + population status"
  if [ ! -f "$SQL_FILE" ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
    exit "$EX_GENERAL"
  fi
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  set +e
  REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "inmemory report query failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  pop="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL im_segments_populated=\([^ ]*\).*/\1/p' | tail -1)"
  flagged="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL tables_flagged_inmemory=\([^ ]*\).*/\1/p' | tail -1)"
  [ -n "${pop:-}" ]     && emit_metric "$SKILL" "$TASK" "$TIER" false im_segments_populated "$pop"
  [ -n "${flagged:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false tables_flagged_inmemory "$flagged"
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "inmemory report complete"
  exit "$EX_OK"
fi

# ============================ ENABLE / DISABLE (T2) =======================
TIER="T2"; TASK="inmemory-$SUBCMD"
SQL_FILE="$SQL_DIR/inmemory_object.sql"

ORIG_ARGS=("$@")
OWNER=""; TABLE=""; LEVEL="MEMCOMPRESS_QUERY"; PRIORITY="NONE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)    OWNER="${2:?}"; shift 2 ;;
    --table)    TABLE="${2:?}"; shift 2 ;;
    --level)    LEVEL="${2:?}"; shift 2 ;;
    --priority) PRIORITY="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

validate_ident() {
  if [ -z "$2" ]; then
    echo "ERROR: --$1 is required." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --$1"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$2" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --$1 '$2' is not a valid Oracle identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier --$1"
    exit "$EX_USAGE"
  fi
}

LEVEL_UC="$(printf '%s' "$LEVEL" | tr '[:lower:]' '[:upper:]')"
PRIORITY_UC="$(printf '%s' "$PRIORITY" | tr '[:lower:]' '[:upper:]')"
IM_ACTION="$(printf '%s' "$SUBCMD" | tr '[:lower:]' '[:upper:]')"   # ENABLE | DISABLE

require_dry_run "${ORIG_ARGS[@]}"
validate_ident owner "$OWNER"
validate_ident table "$TABLE"
OWNER_UC="$(printf '%s' "$OWNER" | tr '[:lower:]' '[:upper:]')"
TABLE_UC="$(printf '%s' "$TABLE" | tr '[:lower:]' '[:upper:]')"

print_banner "$TIER" "REVERSIBLE" "$SUBCMD per-object INMEMORY attribute ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$SUBCMD" = "enable" ]; then
    echo "----- [dry-run] would run on \"$OWNER_UC\".\"$TABLE_UC\": ALTER TABLE ... INMEMORY ($LEVEL_UC, PRIORITY $PRIORITY_UC) -----" >&2
  else
    echo "----- [dry-run] would run on \"$OWNER_UC\".\"$TABLE_UC\": ALTER TABLE ... NO INMEMORY -----" >&2
  fi
  echo "(idempotent: if the table is already in the requested state, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER_UC" table="$TABLE_UC" action="$IM_ACTION" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: table exists AND (for enable) the IM pool is configured. INMEMORY_SIZE=0
# means no IM column store -> the attribute would be inert. We WARN but proceed only
# if the pool exists; if missing, point to the TIER-3 pool-sizing runbook and stop.
im_precheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) tbl_cnt FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';
SELECT value im_size FROM v\$parameter WHERE name='inmemory_size';")" || return 1
  printf '%s' "$out" | grep -Eq '(^| )1( |$)' || return 1   # table must exist
  if [ "$IM_ACTION" = "ENABLE" ]; then
    # Reject an all-zero / absent IM pool for enable (attribute would never populate).
    if printf '%s' "$out" | grep -Eq '(^| )0( |$)'; then return 1; fi
  fi
  return 0
}
if ! precheck "$SKILL" "$TASK" "$TIER" "table exists + (enable) IM pool > 0" -- im_precheck; then
  if [ "$IM_ACTION" = "ENABLE" ]; then
    echo "PRECHECK FAILED: table missing OR INMEMORY_SIZE=0 (no IM column store)." >&2
    echo "  Size the IM pool first -- that needs an instance restart and is TIER 3:" >&2
    echo "  references/runbooks.md#inmemory-pool" >&2
  fi
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE TGT_OWNER=$OWNER_UC
DEFINE TGT_TABLE=$TABLE_UC
DEFINE IM_ACTION=$IM_ACTION
DEFINE IM_LEVEL=$LEVEL_UC
DEFINE IM_PRIORITY=$PRIORITY_UC
@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$OWNER_UC" table="$TABLE_UC" -- "inmemory $SUBCMD failed"
  exit "$EX_GENERAL"
fi

# Postcheck: INMEMORY column reflects intent.
if [ "$SUBCMD" = "enable" ]; then
  EXPECT="ENABLED"
else
  EXPECT="DISABLED"
fi
im_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT NVL(inmemory,'DISABLED') FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
    | grep -q "$EXPECT"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "$OWNER_UC.$TABLE_UC inmemory=$EXPECT" -- im_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER_UC" table="$TABLE_UC" action="$IM_ACTION" -- "inmemory attribute $SUBCMD ensured"
exit "$EX_OK"
