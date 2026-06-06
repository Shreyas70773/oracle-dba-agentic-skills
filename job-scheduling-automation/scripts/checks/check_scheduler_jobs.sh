#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER job + run-detail report (self-executes freely)
#
# Scheduler job monitoring (L1). Queries DBA_SCHEDULER_JOBS,
# DBA_SCHEDULER_RUNNING_JOBS, DBA_SCHEDULER_JOB_RUN_DETAILS and
# DBA_SCHEDULER_PROGRAMS via the SQLcl saved connection dba_ai_conn (wallet-backed).
# Read-only: no DBMS_SCHEDULER mutation, no DML.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_scheduler_jobs.sh [--max-broken N] [--max-failed-runs N] [--help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.
# A "broken job" or "failed run" finding is reported (and logged) but does NOT
# fail the script — monitoring surfaces, it does not crash. Use the KEYVAL metrics
# to drive alerting thresholds downstream.

set -euo pipefail

SKILL="jobs"
TASK="scheduler-job-monitor-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/scheduler_job_status.sql"

MAX_BROKEN=0          # default: any BROKEN job is a finding
MAX_FAILED_RUNS=0     # default: any FAILED run in last 24h is a finding

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-broken N] [--max-failed-runs N]
  --max-broken N        Finding if BROKEN job count exceeds N (default $MAX_BROKEN).
  --max-failed-runs N   Finding if FAILED/ERROR/STOPPED runs in 24h exceed N (default $MAX_FAILED_RUNS).
  --help                Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-broken)      MAX_BROKEN="${2:?value required}"; shift 2 ;;
    --max-failed-runs) MAX_FAILED_RUNS="${2:?value required}"; shift 2 ;;
    --help|-h)         usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only scheduler job status report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting scheduler job status (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "scheduler status query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL lines into metrics + threshold findings.
broken="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL broken_jobs=\([^ ]*\).*/\1/p'      | tail -1)"
disabled="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL disabled_jobs=\([^ ]*\).*/\1/p'    | tail -1)"
running="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL running_jobs=\([^ ]*\).*/\1/p'     | tail -1)"
failed24="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL failed_runs_24h=\([^ ]*\).*/\1/p'  | tail -1)"
withfail="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL jobs_with_failures=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${broken:-}" ]   && emit_metric "$SKILL" "$TASK" "$TIER" false broken_jobs "$broken"
[ -n "${disabled:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false disabled_jobs "$disabled"
[ -n "${running:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false running_jobs "$running"
[ -n "${failed24:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false failed_runs_24h "$failed24"
[ -n "${withfail:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false jobs_with_failures "$withfail"

findings=0
_isnum() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

if _isnum "$broken" && [ "$broken" -gt "$MAX_BROKEN" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=broken_jobs count="$broken" threshold="$MAX_BROKEN" -- "BROKEN scheduler jobs exceed threshold"
  findings=$((findings + 1))
fi
if _isnum "$failed24" && [ "$failed24" -gt "$MAX_FAILED_RUNS" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=failed_runs_24h count="$failed24" threshold="$MAX_FAILED_RUNS" -- "FAILED job runs in last 24h exceed threshold"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "scheduler status report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "scheduler status report complete; no threshold findings"
fi

exit "$EX_OK"
