#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only performance diagnostics report driver (self-executes freely)
#
# One entry point for the read-only (T1) diagnostic reports in this skill. Each
# report runs SELECTs against V$/GV$/DBA_ views through the SQLcl saved connection
# dba_ai_conn (wallet-backed). No DML/DDL, no RMAN, no secrets. Safe to schedule.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). A "finding" (e.g. high hard-parse ratio,
# PX downgrades, stale stats) is reported + logged but never fails the script —
# monitoring surfaces, it does not act. Acting on a finding is T2 (advisor) or
# T3 (parameter/structural changes via references/runbooks.md).
#
# Reports (subcommands):
#   waits            wait event / time-model analysis        -> sql/wait_event_analysis.sql
#   latch            latch & mutex contention analysis       -> sql/latch_mutex_analysis.sql
#   memory           SGA/PGA sizing advisory                 -> sql/memory_advisor.sql
#   optimizer        optimizer parameter & env audit         -> sql/optimizer_param_analysis.sql
#   histogram --owner S [--table T]  histogram/skew analysis -> sql/histogram_skew_analysis.sql
#   parallel         parallel execution (PX) health          -> sql/parallel_exec_analysis.sql
#   indexes  --owner S [--table T]   index strategy analysis -> sql/index_analysis.sql
#   partition --owner S [--table T]  partitioning analysis   -> sql/partition_analysis.sql
#
# Usage:
#   perf_diag.sh waits [--minutes 60] [--top-n 15]
#   perf_diag.sh latch
#   perf_diag.sh memory
#   perf_diag.sh optimizer
#   perf_diag.sh parallel
#   perf_diag.sh histogram --owner SALES [--table ORDERS]
#   perf_diag.sh indexes   --owner SALES [--table ORDERS]
#   perf_diag.sh partition --owner SALES [--table ORDERS]
#
# Exit codes: see _common conventions (0 ok, 2 usage, 3 precheck, 4 connect).

set -euo pipefail

SKILL="performance-tuning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
TIER="T1"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true

OWNER=""
TABLE="%"
MINUTES="60"
TOP_N="15"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)   OWNER="${2:?value required}"; shift 2 ;;
    --table)   TABLE="${2:?value required}"; shift 2 ;;
    --minutes) MINUTES="${2:?value required}"; shift 2 ;;
    --top-n)   TOP_N="${2:?value required}"; shift 2 ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Map subcommand -> (task-id, sql file, needs OWNER?, optional DEFINE block)
case "$SUBCMD" in
  waits)     TASK="waits-l1";      SQL_FILE="wait_event_analysis.sql";    NEEDS_OWNER="no" ;;
  latch)     TASK="latch-l1";      SQL_FILE="latch_mutex_analysis.sql";   NEEDS_OWNER="no" ;;
  memory)    TASK="memory-l1";     SQL_FILE="memory_advisor.sql";         NEEDS_OWNER="no" ;;
  optimizer) TASK="optimizer-l1";  SQL_FILE="optimizer_param_analysis.sql"; NEEDS_OWNER="no" ;;
  parallel)  TASK="parallel-l1";   SQL_FILE="parallel_exec_analysis.sql"; NEEDS_OWNER="no" ;;
  histogram) TASK="histogram-l1";  SQL_FILE="histogram_skew_analysis.sql"; NEEDS_OWNER="yes" ;;
  indexes)   TASK="indexes-l1";    SQL_FILE="index_analysis.sql";         NEEDS_OWNER="yes" ;;
  partition) TASK="partition-l1";  SQL_FILE="partition_analysis.sql";     NEEDS_OWNER="yes" ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown report '$SUBCMD'." >&2; usage; exit "$EX_USAGE" ;;
esac

SQL_PATH="$SQL_DIR/$SQL_FILE"
[ -f "$SQL_PATH" ] || { echo "ERROR: missing SQL: $SQL_PATH" >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL $SQL_PATH"; exit "$EX_GENERAL"; }

# Validate identifiers for OWNER-scoped reports (no injection via DEFINE).
ident_ok() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ "$NEEDS_OWNER" = "yes" ]; then
  if [ -z "$OWNER" ]; then
    echo "ERROR: '$SUBCMD' requires --owner <SCHEMA>." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "missing --owner"
    exit "$EX_USAGE"
  fi
  if ! ident_ok "$OWNER"; then
    echo "ERROR: --owner '$OWNER' is not a valid schema identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid owner"
    exit "$EX_USAGE"
  fi
  # TABLE allows the % wildcard; otherwise must be an identifier.
  if [ "$TABLE" != "%" ] && ! ident_ok "$TABLE"; then
    echo "ERROR: --table '$TABLE' is not a valid table identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid table"
    exit "$EX_USAGE"
  fi
fi
case "$MINUTES" in ''|*[!0-9]*) echo "ERROR: --minutes must be an integer." >&2; exit "$EX_USAGE" ;; esac
case "$TOP_N"   in ''|*[!0-9]*) echo "ERROR: --top-n must be an integer." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only $SUBCMD report"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# Precheck: instance reachable + OPEN via dba_ai_conn (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# Build the SQL payload: DEFINE any needed binds, then @ the report.
build_payload() {
  case "$SUBCMD" in
    waits)
      printf 'DEFINE MINUTES=%s\nDEFINE TOP_N=%s\n@%s\n' "$MINUTES" "$TOP_N" "$SQL_PATH" ;;
    histogram|indexes|partition)
      printf 'DEFINE OWNER=%s\nDEFINE TABLE_NAME=%s\n@%s\n' "$OWNER" "$TABLE" "$SQL_PATH" ;;
    *)
      printf '@%s\n' "$SQL_PATH" ;;
  esac
}

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting $SUBCMD report (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$(build_payload)")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "$SUBCMD report query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

# Turn any KEYVAL lines the SQL emitted into metrics (best-effort, never fatal).
printf '%s\n' "$REPORT" | grep -o 'KEYVAL [^=]*=[^ ]*' | while read -r _kw kv; do
  key="${kv%%=*}"; val="${kv#*=}"
  [ -n "$key" ] && [ -n "$val" ] && emit_metric "$SKILL" "$TASK" "$TIER" false "$key" "$val" || true
done

log_event "$SKILL" "$TASK" "$TIER" false ok report="$SUBCMD" -- "$SUBCMD report complete"
exit "$EX_OK"
