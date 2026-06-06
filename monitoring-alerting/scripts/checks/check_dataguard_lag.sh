#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Data Guard transport/apply lag monitor (self-executes freely)
#
# Data Guard transport/apply lag monitoring (L1). Runs sql/dataguard_lag.sql through the
# SQLcl saved connection dba_ai_conn (wallet-backed). Read-only: SELECT-only, no role
# transition, no dgmgrl action. Surfaces lag + MRP/RFS health for alerting.
#
# For deep diagnosis / role transitions, see references/runbooks.md#dg-lag-deep (host
# dgmgrl/srvctl are outside SQLcl MCP scope and are runbook/host-script territory).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition, Data Guard. Idempotent (read-only).
# Run on the STANDBY for apply-lag truth; on the PRIMARY for transport/dest errors.
#
# Usage:
#   check_dataguard_lag.sh [--max-lag-seconds N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="dataguard-lag-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/dataguard_lag.sql"

MAX_LAG_SECONDS=900

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-lag-seconds N] [--help]
  --max-lag-seconds N  Flag when apply OR transport lag exceeds N seconds (default $MAX_LAG_SECONDS).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-lag-seconds) MAX_LAG_SECONDS="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MAX_LAG_SECONDS" in ''|*[!0-9]*) echo "ERROR: --max-lag-seconds must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only Data Guard lag report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok max_lag_seconds="$MAX_LAG_SECONDS" -- "collecting Data Guard lag (read-only)"

SQL_INPUT="DEFINE MAX_LAG_SECONDS=$MAX_LAG_SECONDS
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "Data Guard lag query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
apply_lag="$(_kv apply_lag_seconds)"
transport_lag="$(_kv transport_lag_seconds)"
mrp="$(_kv mrp_running)"
dest_err="$(_kv dest_errors)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${apply_lag:-}" ]     && _num "$apply_lag"     && emit_metric "$SKILL" "$TASK" "$TIER" false apply_lag_seconds "$apply_lag"
[ -n "${transport_lag:-}" ] && _num "$transport_lag" && emit_metric "$SKILL" "$TASK" "$TIER" false transport_lag_seconds "$transport_lag"
[ -n "${mrp:-}" ]           && emit_metric "$SKILL" "$TASK" "$TIER" false mrp_running "${mrp:-NA}"
[ -n "${dest_err:-}" ]      && _num "$dest_err"      && emit_metric "$SKILL" "$TASK" "$TIER" false dataguard_dest_errors "$dest_err"

findings=0
if _num "$apply_lag" && awk "BEGIN{exit !($apply_lag > $MAX_LAG_SECONDS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=apply_lag_high seconds="$apply_lag" threshold="$MAX_LAG_SECONDS" -- "standby apply lag exceeds threshold; see runbooks.md#dg-lag-deep"
  findings=$((findings + 1))
fi
if _num "$transport_lag" && awk "BEGIN{exit !($transport_lag > $MAX_LAG_SECONDS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=transport_lag_high seconds="$transport_lag" threshold="$MAX_LAG_SECONDS" -- "redo transport lag exceeds threshold; see runbooks.md#dg-lag-deep"
  findings=$((findings + 1))
fi
if [ "${mrp:-1}" = "0" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=mrp_not_running -- "MRP0 (managed recovery) not running on standby; see runbooks.md#dg-lag-deep"
  findings=$((findings + 1))
fi
if _num "$dest_err" && [ "${dest_err%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=dataguard_dest_errors count="$dest_err" -- "archive-dest transport errors present; see runbooks.md#dg-lag-deep"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "Data Guard lag report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "Data Guard lag report complete; within thresholds"
fi

exit "$EX_OK"
