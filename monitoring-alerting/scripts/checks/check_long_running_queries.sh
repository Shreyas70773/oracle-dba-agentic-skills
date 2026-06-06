#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only long-running query / operation monitor (self-executes freely)
#
# Long-running query monitoring (L1). Runs sql/long_running_queries.sql through the SQLcl
# saved connection dba_ai_conn (wallet-backed). Read-only over GV$SESSION_LONGOPS /
# GV$SESSION / GV$SQL. Surfaces operations and active sessions running past a threshold.
# Does NOT kill anything (terminating a session is a separate, gated action).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + RAC). Idempotent.
#
# Usage:
#   check_long_running_queries.sh [--min-secs N] [--max-active-secs N] [--help]
#     --min-secs N         Report operations/sessions running >= N seconds (default 300).
#     --max-active-secs N  Flag when the longest active session exceeds N seconds (default 1800).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="long-running-queries-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/long_running_queries.sql"

MIN_SECS=300
MAX_ACTIVE_SECS=1800

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--min-secs N] [--max-active-secs N] [--help]
  --min-secs N         Report operations/sessions running >= N seconds (default $MIN_SECS).
  --max-active-secs N  Flag when the longest active session exceeds N seconds (default $MAX_ACTIVE_SECS).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --min-secs) MIN_SECS="${2:?value required}"; shift 2 ;;
    --max-active-secs) MAX_ACTIVE_SECS="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MIN_SECS" in ''|*[!0-9]*) echo "ERROR: --min-secs must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$MAX_ACTIVE_SECS" in ''|*[!0-9]*) echo "ERROR: --max-active-secs must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only long-running query report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok min_secs="$MIN_SECS" max_active_secs="$MAX_ACTIVE_SECS" -- "collecting long-running queries (read-only)"

SQL_INPUT="DEFINE min_secs=$MIN_SECS
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "long-running query query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
longops="$(_kv longops_running)"
long_active="$(_kv long_active_sessions)"
max_active="$(_kv max_active_secs)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${longops:-}" ]     && _num "$longops"     && emit_metric "$SKILL" "$TASK" "$TIER" false longops_running "$longops"
[ -n "${long_active:-}" ] && _num "$long_active" && emit_metric "$SKILL" "$TASK" "$TIER" false long_active_sessions "$long_active"
[ -n "${max_active:-}" ]  && _num "$max_active"  && emit_metric "$SKILL" "$TASK" "$TIER" false max_active_secs "$max_active"

findings=0
if _num "$max_active" && [ "$max_active" -gt "$MAX_ACTIVE_SECS" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=long_running_session secs="$max_active" threshold="$MAX_ACTIVE_SECS" -- "active session running beyond threshold; review SQL/plan (terminating a session is a separate gated action)"
  findings=$((findings + 1))
elif _num "$long_active" && [ "$long_active" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=long_active_present count="$long_active" min_secs="$MIN_SECS" -- "sessions active past min-secs threshold (under hard limit); watch for runaway SQL"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "long-running query report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "long-running query report complete; within thresholds"
fi

exit "$EX_OK"
