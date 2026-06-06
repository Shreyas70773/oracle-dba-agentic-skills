#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only patch level report (opatch lsinventory + in-DB datapatch registry) ; self-executes freely
#
# patch_status.sh - L1 patch/upgrade observability. Reports the OS/home patch level
# (opatch lsinventory / lspatches) AND the in-database datapatch registry (via the
# SQLcl saved connection dba_ai_conn). Flags the classic mismatch where a patch is in
# the ORACLE_HOME but datapatch never ran it into the DB (or vice-versa).
#
# Read-only: runs `opatch lspatches/lsinventory` (query only) and SELECT-only SQL.
# No mutation, no DML, no patch apply. Safe to schedule frequently. Idempotent by nature.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Host/OS tool (opatch) cannot go through SQLcl MCP - this is the .sh/.ps1 mechanism
# (will later front a guarded oracle-dba-ops MCP). The in-DB half uses dba_ai_conn.
#
# Usage:
#   patch_status.sh [--oracle-home DIR] [--help]
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.
# Findings (home/DB patch mismatch, opatch missing) are REPORTED, not fatal - T1 surfaces.

set -euo pipefail

SKILL="patching"
TASK="patch-status-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/patch_inventory.sql"

ORACLE_HOME_ARG="${ORACLE_HOME:-}"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--oracle-home DIR]
  --oracle-home DIR   ORACLE_HOME to inspect (default: \$ORACLE_HOME env).
  --help              Show this help.
Read-only (T1). Uses opatch (query) + SQLcl saved connection dba_ai_conn. No credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --oracle-home) ORACLE_HOME_ARG="${2:?value required}"; shift 2 ;;
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only patch level report"

# ---- OS/home side: opatch (query only) -------------------------------------
home_patches=0
opatch_ok="no"
if [ -n "$ORACLE_HOME_ARG" ] && [ -x "$ORACLE_HOME_ARG/OPatch/opatch" ]; then
  OPATCH="$ORACLE_HOME_ARG/OPatch/opatch"
  opatch_ok="yes"
  echo "=== opatch lspatches ($ORACLE_HOME_ARG) ===" >&2
  set +e
  ORACLE_HOME="$ORACLE_HOME_ARG" "$OPATCH" lspatches 2>&1 | _odb_redact
  rc_ls=${PIPESTATUS[0]}
  set -e
  if [ "$rc_ls" -eq 0 ]; then
    home_patches="$(ORACLE_HOME="$ORACLE_HOME_ARG" "$OPATCH" lspatches 2>/dev/null | grep -cE '^[0-9]+;' || true)"
  fi
  echo "=== opatch lsinventory -bugs_fixed (summary) ===" >&2
  set +e
  ORACLE_HOME="$ORACLE_HOME_ARG" "$OPATCH" lsinventory 2>&1 | _odb_redact | sed -n '1,40p'
  set -e
else
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=opatch_unavailable home="${ORACLE_HOME_ARG:-unset}" -- "opatch not found/executable; reporting in-DB registry only"
fi
emit_metric "$SKILL" "$TASK" "$TIER" false home_patch_count "$home_patches"

# ---- In-DB side: datapatch registry via dba_ai_conn ------------------------
if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "in-DB patch inventory query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

# Parse KEYVAL lines.
sqlpatch_rows="$(printf '%s\n' "$REPORT"     | sed -n 's/.*KEYVAL sqlpatch_rows=\([^ ]*\).*/\1/p'     | tail -1)"
sqlpatch_fail="$(printf '%s\n' "$REPORT"     | sed -n 's/.*KEYVAL sqlpatch_failures=\([^ ]*\).*/\1/p' | tail -1)"
inv_components="$(printf '%s\n' "$REPORT"    | sed -n 's/.*KEYVAL invalid_components=\([^ ]*\).*/\1/p'| tail -1)"

[ -n "${sqlpatch_rows:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false db_sqlpatch_rows "$sqlpatch_rows"
[ -n "${sqlpatch_fail:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false db_sqlpatch_failures "$sqlpatch_fail"
[ -n "${inv_components:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_components "$inv_components"

# ---- Findings (reported, not fatal) ----------------------------------------
findings=0
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }

if _num "$sqlpatch_fail" && [ "$sqlpatch_fail" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=datapatch_failures count="$sqlpatch_fail" -- "datapatch rows not in SUCCESS state"
  findings=$((findings + 1))
fi
if _num "$inv_components" && [ "$inv_components" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=invalid_components count="$inv_components" -- "registry components not VALID"
  findings=$((findings + 1))
fi
# Mismatch heuristic: opatch reports home patches but DB registry is empty (datapatch not run).
if [ "$opatch_ok" = "yes" ] && _num "$home_patches" && [ "$home_patches" -gt 0 ] && _num "$sqlpatch_rows" && [ "$sqlpatch_rows" -eq 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=home_db_mismatch home_patches="$home_patches" db_sqlpatch_rows=0 -- "home has patches but datapatch registry is empty; run datapatch -verbose"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "patch status report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "patch status report complete; no findings"
fi

exit "$EX_OK"
