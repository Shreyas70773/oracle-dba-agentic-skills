#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only archived-redo generation rate monitor (self-executes freely)
#
# Archive log generation rate monitoring (L1). Runs sql/archivelog_rate.sql through the
# SQLcl saved connection dba_ai_conn (wallet-backed). Read-only: SELECT-only over
# V$ARCHIVED_LOG / V$LOG_HISTORY. Surfaces per-hour and last-1h redo volume for alerting
# (spikes fill the FRA, saturate Data Guard transport, and signal abnormal DML).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_archivelog_rate.sh [--max-gb-1h N] [--help]
#     --max-gb-1h N  Flag when redo in the last hour exceeds N GB (default 20).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="archivelog-rate-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/archivelog_rate.sql"

MAX_GB_1H=20

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-gb-1h N] [--help]
  --max-gb-1h N  Flag when archived redo in the last hour exceeds N GB (default $MAX_GB_1H).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-gb-1h) MAX_GB_1H="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MAX_GB_1H" in ''|*[!0-9.]*) echo "ERROR: --max-gb-1h must be numeric" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only archive log rate report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok max_gb_1h="$MAX_GB_1H" -- "collecting archive log rate (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "archive log rate query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
gb_1h="$(_kv arch_gb_last_1h)"
gb_24h="$(_kv arch_gb_last_24h)"
switches_1h="$(_kv log_switches_last_1h)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${gb_1h:-}" ]       && _num "$gb_1h"       && emit_metric "$SKILL" "$TASK" "$TIER" false arch_gb_last_1h "$gb_1h"
[ -n "${gb_24h:-}" ]      && _num "$gb_24h"      && emit_metric "$SKILL" "$TASK" "$TIER" false arch_gb_last_24h "$gb_24h"
[ -n "${switches_1h:-}" ] && _num "$switches_1h" && emit_metric "$SKILL" "$TASK" "$TIER" false log_switches_last_1h "$switches_1h"

findings=0
if _num "$gb_1h" && awk "BEGIN{exit !($gb_1h > $MAX_GB_1H)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=archivelog_rate_high gb="$gb_1h" threshold="$MAX_GB_1H" -- "archived redo in last hour exceeds threshold; check for runaway DML / reorg and FRA/DG impact"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "archive log rate report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "archive log rate report complete; within thresholds"
fi

exit "$EX_OK"
