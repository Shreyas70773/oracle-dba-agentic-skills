#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only CVE / patch-level assessment (self-executes freely)
#
# Security CVE patch — ASSESSMENT half (L2). Inventories the in-DB patch level via
# sql/patch_level_report.sql (DBA_REGISTRY_SQLPATCH, registry banner) and, where the
# Oracle Home tooling is present, the OS-side OPatch inventory. Read-only.
#
# The ACTUAL CVE patch APPLICATION (OPatch apply, datapatch, RU/RUR) is host-level,
# structural, and requires downtime/rollback planning -> it is TIER 3 and lives in
# references/runbooks.md#cve-patch. This script only REPORTS the current level so a
# human can compare against the latest Oracle Critical Patch Update advisory.
#
# Runs on Oracle 19c and 23ai EE. Idempotent (read-only).
#
# Usage:  cve_patch_assess.sh [--oracle-home DIR] [--help]
#   --oracle-home DIR  ORACLE_HOME to query with opatch (default: $ORACLE_HOME if set).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="security"
TASK="cve-assess-l2"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/patch_level_report.sql"

ORACLE_HOME_ARG="${ORACLE_HOME:-}"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--oracle-home DIR]
  --oracle-home DIR  ORACLE_HOME to query with opatch (default \$ORACLE_HOME).
  --help             Show this help.
Read-only (T1). In-DB inventory via SQLcl saved connection dba_ai_conn; OS inventory via
opatch lsinventory if OPatch is found. Patch APPLY is T3 -> references/runbooks.md#cve-patch.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --oracle-home) ORACLE_HOME_ARG="${2:?value required}"; shift 2 ;;
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only CVE/patch-level assessment (APPLY is T3 runbook)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "inventorying in-DB patch level (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "patch level query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
db_version="$(_kv db_version)"
latest_patch="$(_kv latest_sqlpatch_time)"
patch_count="$(_kv applied_patch_count)"
invalid_comp="$(_kv invalid_registry_components)"

[ -n "${patch_count:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false applied_patch_count "$patch_count"
[ -n "${invalid_comp:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_registry_components "$invalid_comp"

# OS-side OPatch inventory (best-effort; never fatal).
if [ -n "$ORACLE_HOME_ARG" ] && [ -x "$ORACLE_HOME_ARG/OPatch/opatch" ]; then
  echo "=== OPatch lsinventory (OS side) ==="
  set +e
  "$ORACLE_HOME_ARG/OPatch/opatch" lsinventory -oh "$ORACLE_HOME_ARG" 2>&1 | _odb_redact | head -120
  set -e
else
  echo "(opatch not found under '${ORACLE_HOME_ARG:-<unset ORACLE_HOME>}'; in-DB inventory only)" >&2
fi

# Finding: invalid registry components signal an incomplete datapatch run.
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
if _num "$invalid_comp" && [ "${invalid_comp%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=invalid_registry_components count="$invalid_comp" -- "INVALID registry components — datapatch may be incomplete (runbook #cve-patch)"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok db_version="${db_version:-UNKNOWN}" latest_patch="${latest_patch:-NONE}" applied="${patch_count:-0}" -- "CVE/patch-level assessment complete; compare to latest Oracle CPU advisory"
exit "$EX_OK"
