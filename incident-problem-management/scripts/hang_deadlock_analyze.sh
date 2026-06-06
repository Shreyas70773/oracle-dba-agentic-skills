#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only hang / deadlock analysis (self-executes freely)
#
# Hang / deadlock analysis (L2). Runs the read-only blocking-tree + lock-wait +
# deadlock report through the SQLcl saved connection dba_ai_conn (wallet), then
# classifies whether a true hang is suspected. Read-only: it NEVER kills a session
# (ALTER SYSTEM KILL SESSION) and NEVER takes an oradebug hanganalyze / systemstate
# dump — those are T3 operator actions in references/runbooks.md#hang-deadlock.
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent (read).
# Safe to schedule, e.g. when blocking-lock monitoring fires an alert.
#
# Usage:
#   hang_deadlock_analyze.sh [--block-secs N]
#   hang_deadlock_analyze.sh --block-secs 120     # only flag blocks held > 120s
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.
# A hang/deadlock finding is REPORTED (and routed), not fatal — T1 surfaces.

set -euo pipefail

SKILL="incident"
TASK="hang-deadlock-l2"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_FILE="$SQL_DIR/hang_deadlock_analyze.sql"
RUNBOOK="references/runbooks.md#hang-deadlock"

BLOCK_SECS=60   # threshold (seconds blocked) above which we treat it as actionable

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--block-secs N]
  --block-secs N  Treat a block held longer than N seconds as actionable (default $BLOCK_SECS).
  --help          Show this help.
Read-only (T1). Killing a blocker / hanganalyze / systemstate are T3 -> $RUNBOOK.
Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --block-secs) BLOCK_SECS="${2:?value required}"; shift 2 ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done
case "$BLOCK_SECS" in ''|*[!0-9]*) echo "ERROR: --block-secs must be an integer." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only hang / deadlock analysis (no kill, no dump)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting hang/deadlock snapshot (read-only)"
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "hang/deadlock query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
BLOCKED="$(_kv blocked_sessions)";    BLOCKED="${BLOCKED:-0}"
ROOTS="$(_kv root_blockers)";         ROOTS="${ROOTS:-0}"
LONGEST="$(_kv longest_block_secs)";  LONGEST="${LONGEST:-0}"
DEADLOCKS="$(_kv deadlocks_7d)";      DEADLOCKS="${DEADLOCKS:-0}"
HANG="$(_kv hang_suspected)";         HANG="${HANG:-false}"

emit_metric "$SKILL" "$TASK" "$TIER" false blocked_sessions "$BLOCKED"
emit_metric "$SKILL" "$TASK" "$TIER" false longest_block_secs "$LONGEST"
emit_metric "$SKILL" "$TASK" "$TIER" false deadlocks_7d "$DEADLOCKS"

_int() { case "${1:-}" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
LONGEST_I="$(_int "$LONGEST")"; BLOCKED_I="$(_int "$BLOCKED")"

findings=0
if [ "$HANG" = "true" ]; then
  cat >&2 <<EOF
================================================================================
  HANG SUSPECTED — an INACTIVE root blocker is holding while others wait.
  Killing a blocker / oradebug hanganalyze / systemstate dump are TIER-3 actions.
  DO NOT self-execute. Follow the runbook (operator + approval token):
      $RUNBOOK
  blocked_sessions=$BLOCKED root_blockers=$ROOTS longest_block_secs=$LONGEST
================================================================================
EOF
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=hang_suspected blocked="$BLOCKED" longest_secs="$LONGEST" -- "hang suspected; route to $RUNBOOK"
  findings=$((findings + 1))
elif [ "$BLOCKED_I" -gt 0 ] && [ "$LONGEST_I" -gt "$BLOCK_SECS" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=long_block blocked="$BLOCKED" longest_secs="$LONGEST" threshold="$BLOCK_SECS" -- "long blocking chain; kill is T3 -> $RUNBOOK"
  findings=$((findings + 1))
fi
if [ "$(_int "$DEADLOCKS")" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=deadlocks count="$DEADLOCKS" -- "ORA-00060 deadlocks recorded in last 7d (app design issue)"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "hang/deadlock analysis complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "hang/deadlock analysis complete; no actionable blocking"
fi
exit "$EX_OK"
