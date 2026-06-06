#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only failed-login / security-event review (self-executes freely)
#
# Failed login / security event review (L1). Runs sql/security_events.sql through the
# SQLcl saved connection dba_ai_conn (wallet-backed): failed logons, locked accounts,
# grant/revoke activity, privileged sessions. Read-only — surfaces signals, never acts.
#
# Runs on Oracle 19c and 23ai EE (single_instance + Data Guard). Idempotent (read-only).
#
# Usage:
#   security_event_review.sh [--days N] [--max-failed-logons N] [--help]
#     --days N               window in days (default 1).
#     --max-failed-logons N  finding if failed logons in window exceed N (default 25).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings are reported, not fatal.

set -euo pipefail

SKILL="security"
TASK="security-events-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/security_events.sql"

DAYS=1
MAX_FAILED_LOGONS=25

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--days N] [--max-failed-logons N]
  --days N               Window in days (default $DAYS).
  --max-failed-logons N  Finding if failed logons in window exceed N (default $MAX_FAILED_LOGONS).
  --help                 Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --days)              DAYS="${2:?value required}"; shift 2 ;;
    --max-failed-logons) MAX_FAILED_LOGONS="${2:?value required}"; shift 2 ;;
    --help|-h)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only security-event review"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok days="$DAYS" -- "reviewing security events (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE DAYS=$DAYS
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "security event query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
failed_logons="$(_kv failed_logons_window)"
distinct_users="$(_kv distinct_failed_logon_users)"
locked="$(_kv locked_accounts)"
grants="$(_kv grants_in_window)"

[ -n "${failed_logons:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false failed_logons_window "$failed_logons"
[ -n "${distinct_users:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false distinct_failed_logon_users "$distinct_users"
[ -n "${locked:-}" ]         && emit_metric "$SKILL" "$TASK" "$TIER" false locked_accounts "$locked"
[ -n "${grants:-}" ]         && emit_metric "$SKILL" "$TASK" "$TIER" false grants_in_window "$grants"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$failed_logons" && awk "BEGIN{exit !($failed_logons > $MAX_FAILED_LOGONS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=brute_force_suspected count="$failed_logons" threshold="$MAX_FAILED_LOGONS" -- "failed logons in window exceed threshold (possible brute force)"
  findings=$((findings + 1))
fi
if _num "$grants" && [ "${grants%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=privilege_changes count="$grants" -- "GRANT/REVOKE activity in window — review for unauthorised escalation"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "security event review complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "security event review complete; no threshold findings"
fi

exit "$EX_OK"
