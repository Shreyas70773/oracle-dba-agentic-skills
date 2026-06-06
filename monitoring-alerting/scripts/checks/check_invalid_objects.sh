#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only invalid object monitor (self-executes freely)
#
# Invalid object monitoring (L1). Runs sql/invalid_objects.sql through the SQLcl saved
# connection dba_ai_conn (wallet-backed). Read-only: inventories INVALID objects and
# UNUSABLE indexes. Does NOT recompile (recompilation is a separate T2 action).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_invalid_objects.sh [--max-app-invalid N] [--help]
#     --max-app-invalid N  Findings threshold for app-schema invalids (default 0 = any is a finding).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="invalid-objects-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/invalid_objects.sql"

MAX_APP_INVALID=0

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-app-invalid N] [--help]
  --max-app-invalid N  Flag when app-schema invalid objects exceed N (default $MAX_APP_INVALID).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-app-invalid) MAX_APP_INVALID="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only invalid object report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting invalid object inventory (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "invalid object query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
total="$(_kv invalid_objects_total)"
app="$(_kv invalid_in_app_schemas)"
maint="$(_kv invalid_in_oracle_maint_schemas)"
unusable="$(_kv unusable_indexes)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${total:-}" ]    && _num "$total"    && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_objects_total "$total"
[ -n "${app:-}" ]      && _num "$app"      && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_in_app_schemas "$app"
[ -n "${maint:-}" ]    && _num "$maint"    && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_in_oracle_maint_schemas "$maint"
[ -n "${unusable:-}" ] && _num "$unusable" && emit_metric "$SKILL" "$TASK" "$TIER" false unusable_indexes "$unusable"

findings=0
if _num "$app" && [ "$app" -gt "$MAX_APP_INVALID" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=app_invalid_objects count="$app" threshold="$MAX_APP_INVALID" -- "invalid objects in application schemas exceed threshold"
  findings=$((findings + 1))
fi
if _num "$unusable" && [ "$unusable" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=unusable_indexes count="$unusable" -- "unusable indexes present"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "invalid object report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "invalid object report complete; within thresholds"
fi

exit "$EX_OK"
