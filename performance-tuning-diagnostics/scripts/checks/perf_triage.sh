#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only performance first-response triage (self-executes freely)
#
# L1 first response when "the database is slow". Runs the read-only triage snapshot
# (sql/perf_triage.sql) via the SQLcl saved connection dba_ai_conn (wallet-backed):
# instance state, active session load, current top waits, blocking chains, top SQL,
# and tablespace pressure. Read-only: NO DML/DDL, no mutation. Safe to run anytime
# and to schedule. Findings (blockers present, high CPU, full tablespace) are
# SURFACED and logged, not acted on — T1 reports, it does not change anything.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only).
#
# Usage:
#   perf_triage.sh [--max-tbs-pct N] [--block-warn-secs N] [--help]
#     --max-tbs-pct N      Warn if any tablespace exceeds N% used (default 90).
#     --block-warn-secs N  Warn if any session has been blocked > N seconds (default 30).
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="performance-tuning"
TASK="perf-triage-l1"
TIER="T1"

# This script lives in scripts/checks/, so _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/perf_triage.sql"

MAX_TBS_PCT=90
BLOCK_WARN_SECS=30

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-tbs-pct N] [--block-warn-secs N]
  --max-tbs-pct N      Warn if any tablespace exceeds N% used (default $MAX_TBS_PCT).
  --block-warn-secs N  Warn if any session blocked > N seconds (default $BLOCK_WARN_SECS).
  --help               Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-tbs-pct)     MAX_TBS_PCT="${2:?value required}"; shift 2 ;;
    --block-warn-secs) BLOCK_WARN_SECS="${2:?value required}"; shift 2 ;;
    --help|-h)         usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only performance triage report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
# connect_db is a sourced function; run it in-process (no subshell) so it is visible.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting performance triage snapshot (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "perf triage query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL lines into metrics + threshold findings.
active="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL active_user_sessions=\([^ ]*\).*/\1/p' | tail -1)"
blocked="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL blocked_sessions=\([^ ]*\).*/\1/p'     | tail -1)"
longblk="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL longest_block_secs=\([^ ]*\).*/\1/p'   | tail -1)"
maxtbs="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL max_tbs_pct_used=\([^ ]*\).*/\1/p'     | tail -1)"
cpubusy="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL host_cpu_busy_pct=\([^ ]*\).*/\1/p'    | tail -1)"

[ -n "${active:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false active_user_sessions "$active"
[ -n "${blocked:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false blocked_sessions "$blocked"
[ -n "${longblk:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false longest_block_secs "$longblk"
[ -n "${maxtbs:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false max_tbs_pct_used "$maxtbs"
[ -n "${cpubusy:-}" ] && [ "$cpubusy" != "NULL" ] && emit_metric "$SKILL" "$TASK" "$TIER" false host_cpu_busy_pct "$cpubusy"

findings=0
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

if _num "$longblk" && awk "BEGIN{exit !($longblk > $BLOCK_WARN_SECS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=blocking_session longest_block_secs="$longblk" threshold="$BLOCK_WARN_SECS" -- "session blocked beyond threshold; consider kill_session workflow"
  findings=$((findings + 1))
fi
if _num "$maxtbs" && awk "BEGIN{exit !($maxtbs > $MAX_TBS_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=tablespace_pressure max_tbs_pct_used="$maxtbs" threshold="$MAX_TBS_PCT" -- "tablespace usage exceeds threshold"
  findings=$((findings + 1))
fi
if _num "$cpubusy" && awk "BEGIN{exit !($cpubusy > 90)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=high_host_cpu host_cpu_busy_pct="$cpubusy" -- "host CPU utilization high; review top SQL / sessions"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "perf triage complete WITH findings (review above; next: AWR/ASH/ADDM, top_sql, blockers)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "perf triage complete; no threshold findings"
fi

exit "$EX_OK"
