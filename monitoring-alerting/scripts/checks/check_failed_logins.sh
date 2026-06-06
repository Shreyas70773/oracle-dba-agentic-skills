#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only failed-login / brute-force monitor (self-executes freely)
#
# Failed login attempt monitoring (L1). Runs sql/failed_logins.sql through the SQLcl
# saved connection dba_ai_conn (wallet-backed). Read-only: reads the Unified Audit trail
# (and traditional audit fallback) plus locked accounts. Does NOT lock/unlock accounts.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_failed_logins.sh [--lookback-hours N] [--max-failed N] [--help]
#     --lookback-hours N  Window analysed (default 24).
#     --max-failed N      Flag when failed logons in window exceed N (default 25).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="failed-logins-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/failed_logins.sql"

LOOKBACK_HOURS=24
MAX_FAILED=25

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--lookback-hours N] [--max-failed N] [--help]
  --lookback-hours N  Window analysed in hours (default $LOOKBACK_HOURS).
  --max-failed N      Flag when failed logons in window exceed N (default $MAX_FAILED).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --lookback-hours) LOOKBACK_HOURS="${2:?value required}"; shift 2 ;;
    --max-failed)     MAX_FAILED="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$LOOKBACK_HOURS" in ''|*[!0-9]*) echo "ERROR: --lookback-hours must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$MAX_FAILED"     in ''|*[!0-9]*) echo "ERROR: --max-failed must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only failed-login report (last ${LOOKBACK_HOURS}h)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok lookback_hours="$LOOKBACK_HOURS" -- "collecting failed-login audit (read-only)"

# Pass the lookback window by DEFINE-ing the substitution var before running the script.
SQL_INPUT="DEFINE LOOKBACK_HOURS=$LOOKBACK_HOURS
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "failed-login query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
unified="$(_kv failed_logins_unified)"
trad="$(_kv failed_logins_traditional)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${unified:-}" ] && _num "$unified" && emit_metric "$SKILL" "$TASK" "$TIER" false failed_logins_unified "$unified"
[ -n "${trad:-}" ]    && _num "$trad"    && emit_metric "$SKILL" "$TASK" "$TIER" false failed_logins_traditional "$trad"

# Use whichever trail returned a number; prefer unified.
effective="$unified"
_num "$effective" || effective="$trad"

findings=0
if _num "$effective" && [ "$effective" -gt "$MAX_FAILED" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=excessive_failed_logins count="$effective" threshold="$MAX_FAILED" window_h="$LOOKBACK_HOURS" -- "failed logons in window exceed threshold (possible brute force)"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "failed-login report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "failed-login report complete; within threshold"
fi

exit "$EX_OK"
