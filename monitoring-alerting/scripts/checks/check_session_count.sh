#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only session / connection count monitor (self-executes freely)
#
# Session / connection count monitoring (L1). Runs sql/session_count.sql through the SQLcl
# saved connection dba_ai_conn (wallet-backed). Read-only over V$RESOURCE_LIMIT / V$SESSION.
# Watches approach to PROCESSES/SESSIONS limits (ORA-00018/ORA-00020) and abnormal totals.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_session_count.sh [--warn-pct N] [--crit-pct N] [--help]
#     --warn-pct N  Warn when processes OR sessions exceed N% of limit (default 80).
#     --crit-pct N  Critical when they exceed N% of limit (default 90).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="session-count-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/session_count.sql"

WARN_PCT=80
CRIT_PCT=90

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--warn-pct N] [--crit-pct N] [--help]
  --warn-pct N  Warn when processes/sessions exceed N% of init limit (default $WARN_PCT).
  --crit-pct N  Critical when they exceed N% of init limit (default $CRIT_PCT).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --warn-pct) WARN_PCT="${2:?value required}"; shift 2 ;;
    --crit-pct) CRIT_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only session count report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok warn_pct="$WARN_PCT" crit_pct="$CRIT_PCT" -- "collecting session counts (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "session count query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
total="$(_kv sessions_total)"
active="$(_kv sessions_active)"
blocked="$(_kv sessions_blocked)"
proc_pct="$(_kv processes_pct_of_limit)"
sess_pct="$(_kv sessions_pct_of_limit)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${total:-}" ]    && _num "$total"    && emit_metric "$SKILL" "$TASK" "$TIER" false sessions_total "$total"
[ -n "${active:-}" ]   && _num "$active"   && emit_metric "$SKILL" "$TASK" "$TIER" false sessions_active "$active"
[ -n "${blocked:-}" ]  && _num "$blocked"  && emit_metric "$SKILL" "$TASK" "$TIER" false sessions_blocked "$blocked"
[ -n "${proc_pct:-}" ] && _num "$proc_pct" && emit_metric "$SKILL" "$TASK" "$TIER" false processes_pct_of_limit "$proc_pct"
[ -n "${sess_pct:-}" ] && _num "$sess_pct" && emit_metric "$SKILL" "$TASK" "$TIER" false sessions_pct_of_limit "$sess_pct"

findings=0
_eval_pct() {
  local label="$1" pct="$2"
  if _num "$pct" && awk "BEGIN{exit !($pct >= $CRIT_PCT)}"; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding="${label}_critical" pct="$pct" threshold="$CRIT_PCT" -- "$label near init limit (CRITICAL); risk of ORA-00018/ORA-00020 blocking new logins"
    findings=$((findings + 1))
  elif _num "$pct" && awk "BEGIN{exit !($pct >= $WARN_PCT)}"; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding="${label}_warn" pct="$pct" threshold="$WARN_PCT" -- "$label approaching init limit (WARN)"
    findings=$((findings + 1))
  fi
}
_eval_pct processes "$proc_pct"
_eval_pct sessions "$sess_pct"

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "session count report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "session count report complete; within thresholds"
fi

exit "$EX_OK"
