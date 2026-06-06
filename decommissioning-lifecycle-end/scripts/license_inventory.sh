#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only licensable feature / option usage report
#
# License / inventory reclamation evidence (L2 task, T1 mechanism) for Oracle
# 19c & 23ai, EE, single_instance / Data Guard, on-prem.
#
# What it does:
#   * Runs sql/license_usage_report.sql through the SQLcl saved connection
#     dba_ai_conn (wallet) to document which licensable options/features the
#     database used (DBA_FEATURE_USAGE_STATISTICS, V$OPTION, PDB count, core
#     footprint) so entitlements can be RECLAIMED when the DB is retired.
#   * Pure read-only: no DML/DDL, no --execute. Emits KEYVAL + a metric.
#
# NOTE: This is operational evidence, NOT a contractual license-position statement.
#   Final reclamation (returning entitlements, CMDB/OEM update, LMS posture) is a
#   T3 runbook action -> references/runbooks.md#license-reclaim.
#
# Usage:
#   license_inventory.sh [--help]
#
# Exit codes: 0 ok, 4 connect.

set -euo pipefail

SKILL="decommission"
TASK="license-inventory"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "read-only license/feature-usage report ; no changes"

usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  -h|--help) usage; exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
esac

set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/license_usage_report.sql")"
RC=$?
set -e
printf '%s\n' "$OUT"

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "license report failed (rc=$RC)"
  exit "$EX_CONNECT"
fi

FEAT="$(printf '%s\n' "$OUT" | sed -n 's/^KEYVAL features_currently_used=\([0-9]\{1,\}\).*/\1/p' | tail -1)"
[ -n "$FEAT" ] && emit_metric "$SKILL" "$TASK" "$TIER" false features_currently_used "$FEAT"

log_event "$SKILL" "$TASK" "$TIER" false ok -- "license/feature usage captured for reclamation"
exit "$EX_OK"
