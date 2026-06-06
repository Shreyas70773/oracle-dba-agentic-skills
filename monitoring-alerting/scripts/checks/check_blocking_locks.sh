#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only blocking-lock monitor (self-executes freely)
#
# Blocking lock monitoring (L1). Runs sql/blocking_locks.sql through the SQLcl saved
# connection dba_ai_conn (wallet-backed). Read-only over GV$SESSION / GV$LOCK: surfaces
# blocker->waiter chains and how long waiters have been blocked. Does NOT kill sessions
# (ALTER SYSTEM KILL SESSION is a separate, gated action — not done here).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + RAC). Idempotent.
#
# Usage:
#   check_blocking_locks.sh [--max-block-secs N] [--help]
#     --max-block-secs N  Flag when any session has been blocked > N seconds (default 120).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="blocking-locks-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/blocking_locks.sql"

MAX_BLOCK_SECS=120

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-block-secs N] [--help]
  --max-block-secs N  Flag when any session has been blocked > N seconds (default $MAX_BLOCK_SECS).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-block-secs) MAX_BLOCK_SECS="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MAX_BLOCK_SECS" in ''|*[!0-9]*) echo "ERROR: --max-block-secs must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only blocking lock report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok max_block_secs="$MAX_BLOCK_SECS" -- "collecting blocking locks (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "blocking lock query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
blocked="$(_kv blocked_sessions)"
blockers="$(_kv blocking_sessions)"
max_secs="$(_kv max_block_secs)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${blocked:-}" ]  && _num "$blocked"  && emit_metric "$SKILL" "$TASK" "$TIER" false blocked_sessions "$blocked"
[ -n "${blockers:-}" ] && _num "$blockers" && emit_metric "$SKILL" "$TASK" "$TIER" false blocking_sessions "$blockers"
[ -n "${max_secs:-}" ] && _num "$max_secs" && emit_metric "$SKILL" "$TASK" "$TIER" false max_block_secs "$max_secs"

findings=0
if _num "$max_secs" && [ "$max_secs" -gt "$MAX_BLOCK_SECS" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=blocking_lock_long secs="$max_secs" threshold="$MAX_BLOCK_SECS" blocked="${blocked:-0}" -- "session(s) blocked beyond threshold; review blocker chain (KILL SESSION is a separate gated action)"
  findings=$((findings + 1))
elif _num "$blocked" && [ "$blocked" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=blocking_present blocked="$blocked" blockers="${blockers:-0}" -- "blocking chains present (under time threshold); watch for escalation"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "blocking lock report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "blocking lock report complete; no blocking detected"
fi

exit "$EX_OK"
