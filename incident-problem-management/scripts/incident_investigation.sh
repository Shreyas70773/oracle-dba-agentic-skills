#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only incident investigation / correlation (self-executes freely)
#
# Incident investigation (L2). Correlates the incident window across the alert log,
# ADR incidents, ASH load (top waits / SQL), and recent parameter changes through the
# SQLcl saved connection dba_ai_conn (wallet), so a human can build the timeline for
# an investigation / RCA writeup. Read-only: no DML/DDL, no kill, no host action.
#
# This is the L2 evidence-gathering step. The L3 root-cause-analysis WRITEUP and the
# performance-incident war-room are operator-driven and live in
# references/runbooks.md#rca and #war-room.
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent (read).
# ASH sections require the Diagnostics Pack license; they degrade gracefully if absent.
#
# Usage:
#   incident_investigation.sh [--window-hours N] [--incident INC0012345]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="incident"
TASK="incident-investigation-l2"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_FILE="$SQL_DIR/incident_investigation.sql"

WIN_HOURS=6
INCIDENT=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--window-hours N] [--incident <ID>]
  --window-hours N  Investigation window, hours back from now (default $WIN_HOURS).
  --incident <ID>   Optional incident/ticket id for log correlation (e.g. INC0012345).
  --help            Show this help.
Read-only (T1). RCA writeup / war-room are L3 -> references/runbooks.md#rca, #war-room.
Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-hours) WIN_HOURS="${2:?value required}"; shift 2 ;;
    --incident)     INCIDENT="${2:?value required}"; shift 2 ;;
    --help|-h)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done
case "$WIN_HOURS" in ''|*[!0-9]*) echo "ERROR: --window-hours must be an integer." >&2; exit "$EX_USAGE" ;; esac
if [ -n "$INCIDENT" ] && ! printf '%s' "$INCIDENT" | grep -Eq '^[A-Za-z0-9._-]{3,64}$'; then
  echo "ERROR: --incident '$INCIDENT' is not a valid ticket id." >&2
  exit "$EX_USAGE"
fi

print_banner "$TIER" OBSERVE "read-only incident investigation (window ${WIN_HOURS}h)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="${INCIDENT:-none}" window_hours="$WIN_HOURS" -- "correlating incident window (read-only)"
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE WIN_HOURS=$WIN_HOURS
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "investigation query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
ALERTS="$(_kv alert_events_in_window)";  ALERTS="${ALERTS:-0}"
INC_W="$(_kv incidents_in_window)";       INC_W="${INC_W:-0}"
PARAMS="$(_kv modified_params)";          PARAMS="${PARAMS:-0}"

emit_metric "$SKILL" "$TASK" "$TIER" false alert_events_in_window "$ALERTS"
emit_metric "$SKILL" "$TASK" "$TIER" false incidents_in_window "$INC_W"

_int() { case "${1:-}" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
if [ "$(_int "$INC_W")" -gt 0 ]; then
  echo "----- $INC_W ADR incident(s) in window -> consider scripts/collect_diagnostics.sh and (if internal) runbooks.md#ora-600-7445 -----" >&2
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="${INCIDENT:-none}" alerts="$ALERTS" incidents="$INC_W" modified_params="$PARAMS" -- "investigation correlation complete"
exit "$EX_OK"
