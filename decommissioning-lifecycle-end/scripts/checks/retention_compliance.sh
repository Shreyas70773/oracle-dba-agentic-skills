#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only data-retention / archival compliance snapshot
#
# Data archival & retention compliance reporting (L3 task; the read-only EVIDENCE
# half is T1 here, the ENFORCEMENT/purge half is T3 -> references/runbooks.md).
# For Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
#
# What it does:
#   * Runs sql/retention_compliance_report.sql through the SQLcl saved connection
#     dba_ai_conn (wallet): app data footprint, ILM/ADO policies, Flashback Data
#     Archive assignments. Proves the retention posture for compliance sign-off.
#   * Pure read-only: no DML/DDL, no --execute. Emits KEYVAL + a metric.
#
# Usage:
#   checks/retention_compliance.sh [--help]
#
# Exit codes: 0 ok, 4 connect.

set -euo pipefail

SKILL="decommission"
TASK="retention-compliance"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "read-only retention/archival compliance report ; no changes"

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  -h|--help) usage; exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
esac

set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/retention_compliance_report.sql")"
RC=$?
set -e
printf '%s\n' "$OUT"

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "retention compliance report failed (rc=$RC)"
  exit "$EX_CONNECT"
fi

FDA="$(printf '%s\n' "$OUT" | sed -n 's/^KEYVAL fda_tracked_tables=\([0-9]\{1,\}\).*/\1/p' | tail -1)"
[ -n "$FDA" ] && emit_metric "$SKILL" "$TASK" "$TIER" false fda_tracked_tables "$FDA"

log_event "$SKILL" "$TASK" "$TIER" false ok -- "retention/archival compliance posture captured"
exit "$EX_OK"
