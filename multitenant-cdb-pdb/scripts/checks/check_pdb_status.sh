#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only CDB/PDB status report (self-executes freely)
#
# PDB status monitoring (L1). Queries V$PDBS, CDB_PDBS, DBA_PDB_SAVED_STATES and
# PDB_PLUG_IN_VIOLATIONS via the SQLcl saved connection dba_ai_conn (wallet-backed).
# Read-only: no ALTER PLUGGABLE DATABASE, no DDL, no DML.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_pdb_status.sh [--max-restricted N] [--max-violations N] [--help]
#     --max-restricted N   warn if more than N PDBs are RESTRICTED (default 0)
#     --max-violations N   warn if more than N unresolved plug-in violations (default 0)
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.
# Findings are surfaced + logged but do NOT fail the script (monitoring surfaces,
# it does not act). Use the KEYVAL metrics for downstream alerting thresholds.

set -euo pipefail

SKILL="multitenant"
TASK="pdb-status-l1"
TIER="T1"

# This script lives in scripts/checks/, so _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/pdb_status.sql"

MAX_RESTRICTED=0
MAX_VIOLATIONS=0

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-restricted N] [--max-violations N]
  --max-restricted N   Warn if more than N PDBs are RESTRICTED (default $MAX_RESTRICTED).
  --max-violations N   Warn if more than N unresolved plug-in violations (default $MAX_VIOLATIONS).
  --help               Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-restricted) MAX_RESTRICTED="${2:?value required}"; shift 2 ;;
    --max-violations) MAX_VIOLATIONS="${2:?value required}"; shift 2 ;;
    --help|-h)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only CDB/PDB status report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting CDB/PDB status (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "pdb status query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL metrics emitted by the SQL.
_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\([^ ]*\).*/\1/p" | tail -1; }
total_pdbs="$(_kv total_pdbs)"
rw="$(_kv pdbs_read_write)"
mounted="$(_kv pdbs_mounted)"
restricted="$(_kv pdbs_restricted)"
violations="$(_kv unresolved_violations)"

[ -n "${total_pdbs:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false total_pdbs "$total_pdbs"
[ -n "${rw:-}" ]         && emit_metric "$SKILL" "$TASK" "$TIER" false pdbs_read_write "$rw"
[ -n "${mounted:-}" ]    && emit_metric "$SKILL" "$TASK" "$TIER" false pdbs_mounted "$mounted"
[ -n "${restricted:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false pdbs_restricted "$restricted"
[ -n "${violations:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false unresolved_violations "$violations"

# Threshold findings — reported, not fatal.
findings=0
_isnum() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

if _isnum "$restricted" && [ "$restricted" -gt "$MAX_RESTRICTED" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=restricted_pdbs count="$restricted" threshold="$MAX_RESTRICTED" -- "PDBs open RESTRICTED (check violations)"
  findings=$((findings + 1))
fi
if _isnum "$violations" && [ "$violations" -gt "$MAX_VIOLATIONS" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=plug_in_violations count="$violations" threshold="$MAX_VIOLATIONS" -- "unresolved PDB plug-in violations"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "PDB status report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "PDB status report complete; no threshold findings"
fi

exit "$EX_OK"
