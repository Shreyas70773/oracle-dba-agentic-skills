#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | gather FIXED-OBJECT and/or DATA-DICTIONARY statistics ; --dry-run default ; --execute to act
#
# Gather fixed-object (X$) and/or data-dictionary (SYS) statistics for Oracle 19c &
# 23ai, EE, single_instance / Data Guard. THIS WRAPPER is the only sanctioned entry
# point — never @ sql/gather_fixed_dict_stats.sql directly.
#
# Mutates dictionary / fixed-object stats only (no application data). REVERSIBLE via
# the stats history: DBMS_STATS.RESTORE_DICTIONARY_STATS / RESTORE_FIXED_OBJECTS_STATS
# (see references/runbooks.md#optimizer-param-tuning). Gated at T2: --dry-run is the
# DEFAULT (previews the calls and exits noop); --execute is required to gather.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   gather_fixed_dict_stats.sh [--kind FIXED|DICT|BOTH] [--execute]
#     --kind K   FIXED (X$ behind V$ views) | DICT (SYS dictionary) | BOTH (default).
#     --execute  Actually gather. Without it, dry-run preview only.
#
# Guidance: gather FIXED-object stats when a REPRESENTATIVE workload is running; gather
# DICTIONARY stats after large DDL churn or a version/patch change. Typically a
# monthly / post-patch cadence, not nightly.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 4 connect, 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="gather-fixed-dict-stats"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/gather_fixed_dict_stats.sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
KIND="BOTH"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --kind)    KIND="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

KIND="$(printf '%s' "$KIND" | tr '[:lower:]' '[:upper:]')"
print_banner "$TIER" "REVERSIBLE" "gather fixed/dict stats kind=$KIND ; --dry-run default ; --execute to act"

case "$KIND" in FIXED|DICT|BOTH) : ;; *) echo "ERROR: --kind must be FIXED, DICT or BOTH." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid kind"; exit "$EX_USAGE" ;; esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  [ "$KIND" != "DICT" ]  && echo "[dry-run] WOULD run DBMS_STATS.GATHER_FIXED_OBJECTS_STATS" >&2
  [ "$KIND" != "FIXED" ] && echo "[dry-run] WOULD run DBMS_STATS.GATHER_DICTIONARY_STATS (GATHER AUTO)" >&2
  echo "[dry-run] rollback after execute: DBMS_STATS.RESTORE_DICTIONARY_STATS / RESTORE_FIXED_OBJECTS_STATS (see runbook)." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop kind="$KIND" -- "dry-run preview; --execute to gather"
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok kind="$KIND" -- "gathering fixed/dictionary statistics"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE STAT_KIND=$KIND
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" kind="$KIND" -- "gather_fixed_dict_stats.sql failed"
  exit "$rc"
fi

# Postcheck: freshness advanced for the requested kind (within last day).
gfd_postcheck() {
  local q
  case "$KIND" in
    FIXED) q="SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE object_type='FIXED TABLE';" ;;
    DICT)  q="SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE owner='SYS' AND object_type='TABLE';" ;;
    *)     q="SELECT CASE WHEN MAX(last_analyzed) > SYSDATE-1 THEN 'FRESH' ELSE 'STALE' END FROM dba_tab_statistics WHERE object_type IN ('FIXED TABLE','TABLE') AND (object_type='FIXED TABLE' OR owner='SYS');" ;;
  esac
  connect_db "$SKILL" "$TASK" "SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
$q" | grep -qi 'FRESH'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "fixed/dict stats freshness advanced (kind=$KIND)" -- gfd_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok kind="$KIND" -- "fixed/dictionary statistics gathered; freshness verified"
exit "$EX_OK"
