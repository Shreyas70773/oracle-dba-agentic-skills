#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Privilege analysis — CAPTURE control half (L2). Creates+enables (start) or
# disables+generates results (stop) a DBMS_PRIVILEGE_CAPTURE policy via
# sql/privilege_capture_manage.sql through the SQLcl saved connection dba_ai_conn.
#
# A capture only RECORDS privilege usage; it grants/revokes NOTHING — so it is fully
# reversible (stop disables it) and idempotent (start on an enabled capture = no-op,
# stop on a disabled one = just regenerates the result set). Acting on the UNUSED list
# (REVOKE for least privilege) is operator-driven and lives in runbook #priv-analysis.
# Read the results with scripts/checks/privilege_analysis_report.sh.
#
#   --dry-run (DEFAULT) prints current captures + the intended START/STOP; changes nothing.
#   --execute           applies it, then verifies via dba_priv_captures.
#
# Usage:
#   privilege_analysis.sh --action start --capture APP_LEAST_PRIV [--execute]
#   privilege_analysis.sh --action stop  --capture APP_LEAST_PRIV [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="security"
TASK="privilege-analysis"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_DIR="$SCRIPT_DIR/../sql"
MANAGE_SQL="$SQL_DIR/privilege_capture_manage.sql"

CAP_NAME="APP_LEAST_PRIV"
ACTION="start"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --action start|stop --capture NAME [--dry-run|--execute]
  --action ACT     start (create-if-absent + enable) or stop (disable + generate result).
  --capture NAME   capture policy name (default $CAP_NAME).
  --dry-run        Preview only (DEFAULT).
  --execute        Apply.
In-DB via SQLcl saved connection dba_ai_conn (wallet). No credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)  ACTION="${2:?value required}"; shift 2 ;;
    --capture) CAP_NAME="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "start/stop privilege-analysis capture ; --dry-run default, --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if ! printf '%s' "$CAP_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --capture '$CAP_NAME' is not a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid capture name"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')" in
  start) CAP_ACTION="START" ;;
  stop)  CAP_ACTION="STOP" ;;
  *) echo "ERROR: --action must be start|stop." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid action"
     exit "$EX_USAGE" ;;
esac

list_captures() { connect_db "$SKILL" "$TASK" "SELECT name||' '||type||' enabled='||enabled FROM dba_priv_captures ORDER BY name;"; }

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] CURRENT privilege-analysis captures:" >&2
  list_captures || true
  echo "[dry-run] WOULD run: $CAP_ACTION capture '$CAP_NAME'" >&2
  echo "          (idempotent: start on already-enabled = no-op; stop regenerates results)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop capture="$CAP_NAME" action="$CAP_ACTION" -- "dry-run preview; --execute to apply"
  exit "$EX_OK"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
OUT="$(connect_db "$SKILL" "$TASK" "DEFINE CAP_NAME=$CAP_NAME
DEFINE CAP_ACTION=$CAP_ACTION
@$MANAGE_SQL")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" capture="$CAP_NAME" action="$CAP_ACTION" -- "capture management failed"
  exit "$EX_GENERAL"
fi

# Postcheck: for START the capture exists & is enabled; for STOP it is not enabled.
post_capture() {
  local s
  s="$(connect_db "$SKILL" "$TASK" "SELECT 'CAP '||name||' '||enabled FROM dba_priv_captures WHERE name=UPPER('$CAP_NAME');")" || return 1
  if [ "$CAP_ACTION" = "START" ]; then
    printf '%s' "$s" | grep -Eqi "CAP $CAP_NAME .*YES"
  else
    ! printf '%s' "$s" | grep -Eqi "CAP $CAP_NAME .*YES"
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "capture $CAP_NAME ${CAP_ACTION}ed" -- post_capture; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false privilege_capture_changed 1
log_event "$SKILL" "$TASK" "$TIER" false ok capture="$CAP_NAME" action="$CAP_ACTION" -- "privilege-analysis capture state ensured (rollback: run the opposite --action)"
exit "$EX_OK"
