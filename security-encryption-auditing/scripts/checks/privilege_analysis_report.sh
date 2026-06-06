#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only privilege-analysis results report (self-executes freely)
#
# Privilege analysis — REPORT half (L2). Reads the USED/UNUSED privileges captured by
# a named DBMS_PRIVILEGE_CAPTURE policy via sql/privilege_analysis_report.sql through
# the SQLcl saved connection dba_ai_conn. Read-only: it never revokes anything.
# Starting/stopping a capture is the T2 wrapper privilege_analysis.{sh,ps1}; acting on
# the UNUSED list (REVOKE) is operator-driven least-privilege work (runbook #priv-analysis).
#
# Runs on Oracle 19c and 23ai EE (Privilege Analysis is usable in EE without an extra
# option license since 12c). Idempotent (read-only).
#
# Usage:  privilege_analysis_report.sh [--capture NAME] [--help]
#   --capture NAME  capture policy name (default APP_LEAST_PRIV).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="security"
TASK="priv-analysis-report-l2"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/privilege_analysis_report.sql"

CAP_NAME="APP_LEAST_PRIV"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--capture NAME]
  --capture NAME  Capture policy name (default $CAP_NAME).
  --help          Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --capture) CAP_NAME="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate the capture name is a sane Oracle identifier (no injection).
if ! printf '%s' "$CAP_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --capture '$CAP_NAME' is not a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid capture name"
  exit "$EX_USAGE"
fi

print_banner "$TIER" OBSERVE "read-only privilege-analysis results report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok capture="$CAP_NAME" -- "reporting privilege-analysis results (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE CAP_NAME=$CAP_NAME
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "privilege-analysis report query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
exists="$(_kv capture_exists)"
used="$(_kv used_sysprivs)"
unused_sys="$(_kv unused_sysprivs)"
unused_obj="$(_kv unused_objprivs)"

[ -n "${used:-}" ]       && emit_metric "$SKILL" "$TASK" "$TIER" false used_sysprivs "$used"
[ -n "${unused_sys:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false unused_sysprivs "$unused_sys"
[ -n "${unused_obj:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false unused_objprivs "$unused_obj"

if [ "${exists:-NO}" != "YES" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=no_capture capture="$CAP_NAME" -- "capture does not exist — start one with privilege_analysis.sh start (T2)"
else
  _num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
  if _num "$unused_sys" && [ "${unused_sys%.*}" -gt 0 ] 2>/dev/null; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=unused_privileges unused_sys="${unused_sys}" unused_obj="${unused_obj:-0}" -- "UNUSED privileges present — review for least-privilege REVOKE (runbook #priv-analysis)"
  fi
fi

log_event "$SKILL" "$TASK" "$TIER" false ok capture="$CAP_NAME" exists="${exists:-NO}" -- "privilege-analysis report complete"
exit "$EX_OK"
