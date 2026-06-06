#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only pre-decommission inventory + readiness snapshot
#
# Pre-decommission inventory (L2 task, T1 mechanism) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does:
#   * Runs sql/predecommission_inventory.sql through the SQLcl saved connection
#     dba_ai_conn (wallet) to capture identity, size, schemas, sessions, links,
#     jobs, Data Guard role and last-backup age BEFORE a database is retired.
#   * Pure read-only: no DML/DDL, no --execute. Emits KEYVAL lines + a metric.
#
# Usage:
#   predecommission_inventory.sh [--help]
#
# Exit codes: 0 ok, 4 connect.

set -euo pipefail

SKILL="decommission"
TASK="predecommission-inventory"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "read-only pre-decommission inventory ; no changes"

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  -h|--help) usage; exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
esac

set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/predecommission_inventory.sql")"
RC=$?
set -e
printf '%s\n' "$OUT"

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "inventory query failed (rc=$RC)"
  exit "$EX_CONNECT"
fi

# Surface the active-session count as a metric for trend/threshold tooling.
SESS="$(printf '%s\n' "$OUT" | sed -n 's/^KEYVAL active_user_sessions=\([0-9]\{1,\}\).*/\1/p' | tail -1)"
[ -n "$SESS" ] && emit_metric "$SKILL" "$TASK" "$TIER" false active_user_sessions "$SESS"

log_event "$SKILL" "$TASK" "$TIER" false ok -- "pre-decommission inventory captured"
exit "$EX_OK"
