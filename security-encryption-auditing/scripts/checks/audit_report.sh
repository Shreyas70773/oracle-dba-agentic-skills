#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only audit-trail report (self-executes freely)
#
# Audit report generation (L1). Runs sql/audit_report.sql through the SQLcl saved
# connection dba_ai_conn (wallet-backed) and surfaces audit activity, enabled
# policies, top actions, privileged actions, and failed-action counts. Read-only:
# no DML/DDL, no audit purge (purge is a separate gated task).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule.
#
# Usage:
#   audit_report.sh [--days N] [--max-failed N] [--help]
#     --days N        audit window in days (default 1).
#     --max-failed N  emit a finding if failed audited actions in window exceed N (default 50).
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.
# A "finding" is reported + logged but does NOT fail the script (T1 surfaces, never acts).

set -euo pipefail

SKILL="security"
TASK="audit-report-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/audit_report.sql"

DAYS=1
MAX_FAILED=50

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--days N] [--max-failed N]
  --days N        Audit window in days (default $DAYS).
  --max-failed N  Finding if failed audited actions in window exceed N (default $MAX_FAILED).
  --help          Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --days)       DAYS="${2:?value required}"; shift 2 ;;
    --max-failed) MAX_FAILED="${2:?value required}"; shift 2 ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only audit-trail report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: dba_ai_conn reachable (read-only probe). connect_db is sourced; run in-process.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok days="$DAYS" -- "generating audit report (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE DAYS=$DAYS
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "audit report query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL lines into metrics + threshold finding.
_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
enabled_pol="$(_kv enabled_unified_policies)"
events="$(_kv unified_events_window)"
failed="$(_kv failed_actions_window)"
unified_on="$(_kv unified_auditing)"

[ -n "${enabled_pol:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false enabled_unified_policies "$enabled_pol"
[ -n "${events:-}" ]      && emit_metric "$SKILL" "$TASK" "$TIER" false unified_events_window "$events"
[ -n "${failed:-}" ]      && emit_metric "$SKILL" "$TASK" "$TIER" false failed_actions_window "$failed"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$enabled_pol" && [ "${enabled_pol%.*}" -eq 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=no_enabled_audit_policies -- "no Unified Audit policies are enabled — auditing may be ineffective"
  findings=$((findings + 1))
fi
if _num "$failed" && awk "BEGIN{exit !($failed > $MAX_FAILED)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=high_failed_actions count="$failed" threshold="$MAX_FAILED" -- "failed audited actions exceed threshold"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok unified_auditing="${unified_on:-UNKNOWN}" findings="$findings" -- "audit report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok unified_auditing="${unified_on:-UNKNOWN}" findings=0 -- "audit report complete; no threshold findings"
fi

exit "$EX_OK"
