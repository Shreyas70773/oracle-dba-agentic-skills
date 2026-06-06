#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only database up/down + instance availability check (self-executes freely)
#
# L1 monitoring: "Database up/down monitoring" + "Instance availability check".
# Runs sql/db_instance_status.sql via the SQLcl saved connection dba_ai_conn
# (wallet-backed) and turns its KEYVAL lines into metrics + threshold findings.
# Read-only: no DML/DDL, no instance state change. Mechanism: sqlcl-mcp (SQL is the
# real work; this is the host-side scheduler/alerting wrapper).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_db_instance.sh [--help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck/connect-down.
# An UNAVAILABLE instance is a real outage, so unlike pure threshold findings this
# script exits non-zero (EX_PRECHECK) when it cannot reach the DB OR the DB reports
# instance_available=0 — that is the signal a pager wants.

set -euo pipefail

SKILL="monitoring"
TASK="db-instance-availability-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/db_instance_status.sql"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--help]
  Read-only (T1) database up/down + instance availability check.
  Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
  Exits non-zero if the DB is unreachable or reports instance_available=0.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only DB up/down + instance availability"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# A failure to connect IS the finding for an availability check: log it as a
# DOWN event and exit EX_PRECHECK so a scheduler/pager treats it as an outage.
log_event "$SKILL" "$TASK" "$TIER" false ok -- "probing instance availability (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e

if [ "$rc" -ne 0 ]; then
  emit_metric "$SKILL" "$TASK" "$TIER" false instance_available 0
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" finding=db_unreachable -- "DB DOWN or dba_ai_conn unreachable (rc=$rc)"
  exit "$EX_PRECHECK"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL metrics emitted by the SQL.
inst_status="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL instance_status=\([^ ]*\).*/\1/p' | tail -1)"
open_mode="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL open_mode=\([^ ]*\).*/\1/p'   | tail -1)"
db_role="$(printf '%s\n' "$REPORT"     | sed -n 's/.*KEYVAL database_role=\([^ ]*\).*/\1/p' | tail -1)"
available="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL instance_available=\([^ ]*\).*/\1/p' | tail -1)"
pdbs_down="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL pdbs_not_open=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${available:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false instance_available "$available"
[ -n "${pdbs_down:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false pdbs_not_open "$pdbs_down"

if [ "${available:-0}" = "1" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok status="${inst_status:-?}" open_mode="${open_mode:-?}" role="${db_role:-?}" -- "instance AVAILABLE"
else
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" status="${inst_status:-?}" open_mode="${open_mode:-?}" role="${db_role:-?}" finding=instance_unavailable -- "instance NOT available"
  exit "$EX_PRECHECK"
fi

# Closed PDBs are reported (not fatal at the CDB level).
if [ -n "${pdbs_down:-}" ] && [ "${pdbs_down%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=pdbs_not_open count="$pdbs_down" -- "one or more PDBs not READ WRITE/READ ONLY"
fi

exit "$EX_OK"
