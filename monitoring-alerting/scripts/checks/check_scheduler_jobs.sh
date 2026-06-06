#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER / cron job failure monitor (self-executes freely)
#
# Scheduler / cron job failure monitoring (L1). Runs sql/scheduler_job_failures.sql through
# the SQLcl saved connection dba_ai_conn (wallet-backed). Read-only: reports broken/disabled
# jobs and failed runs. Does NOT enable, disable, drop, or re-run any job.
#
# (DB-side scheduler == the supported "cron" mechanism on Oracle 19c/23ai. OS-level cron/Task
# Scheduler failures of THIS skill's own jobs are surfaced via the monitoring log + alerting.)
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_scheduler_jobs.sh [--lookback-hours N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="scheduler-jobs-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/scheduler_job_failures.sql"

LOOKBACK_HOURS=24

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--lookback-hours N] [--help]
  --lookback-hours N  Window analysed for failed runs in hours (default $LOOKBACK_HOURS).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --lookback-hours) LOOKBACK_HOURS="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$LOOKBACK_HOURS" in ''|*[!0-9]*) echo "ERROR: --lookback-hours must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only scheduler job-failure report (last ${LOOKBACK_HOURS}h)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok lookback_hours="$LOOKBACK_HOURS" -- "collecting scheduler job status (read-only)"

SQL_INPUT="DEFINE LOOKBACK_HOURS=$LOOKBACK_HOURS
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "scheduler job query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
broken="$(_kv scheduler_jobs_broken)"
disabled="$(_kv scheduler_jobs_disabled)"
runs_failed="$(_kv scheduler_runs_failed_window)"
autotask="$(_kv autotask_failed_window)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${broken:-}" ]      && _num "$broken"      && emit_metric "$SKILL" "$TASK" "$TIER" false scheduler_jobs_broken "$broken"
[ -n "${disabled:-}" ]    && _num "$disabled"    && emit_metric "$SKILL" "$TASK" "$TIER" false scheduler_jobs_disabled "$disabled"
[ -n "${runs_failed:-}" ] && _num "$runs_failed" && emit_metric "$SKILL" "$TASK" "$TIER" false scheduler_runs_failed_window "$runs_failed"
[ -n "${autotask:-}" ]    && _num "$autotask"    && emit_metric "$SKILL" "$TASK" "$TIER" false autotask_failed_window "$autotask"

findings=0
_flag() { if _num "$2" && [ "$2" -gt 0 ]; then log_event "$SKILL" "$TASK" "$TIER" false ok finding="$1" count="$2" -- "$1 detected"; findings=$((findings + 1)); fi; }
_flag scheduler_jobs_broken        "${broken:-0}"
_flag scheduler_runs_failed_window "${runs_failed:-0}"
_flag autotask_failed_window       "${autotask:-0}"

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "scheduler report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "scheduler report complete; no failed/broken jobs in window"
fi

exit "$EX_OK"
