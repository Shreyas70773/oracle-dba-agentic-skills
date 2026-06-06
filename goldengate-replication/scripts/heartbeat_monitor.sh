#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only GoldenGate heartbeat-table health + freshness
#
# Monitors the GoldenGate automatic heartbeat (ADD HEARTBEATTABLE) for OGG 19c & 21c+
# against Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
#
# What it does (READ-ONLY):
#   * Runs sql/heartbeat_status.sql via dba_ai_conn: confirms the heartbeat is INSTALLED,
#     measures seed-row FRESHNESS (how long since the last beat — a stall early-warning),
#     and reports per-path outgoing/incoming lag the heartbeat records.
#   * Compares the worst freshness/lag against --stale and emits a severity metric.
#
# This task is mostly in-database (heartbeat tables/views are queried via dba_ai_conn);
# the host wrapper only adds threshold logic, metrics, and structured logging. There is
# no ggsci call here — heartbeat freshness lives entirely in the DB dictionary.
#
# Credentials: SQLcl via the wallet-backed saved connection dba_ai_conn. No plaintext.
#
# Usage:
#   heartbeat_monitor.sh [--stale SEC] [-h|--help]
#
# Options:
#   --stale SEC   staleness threshold seconds (default 120). Older => severity warning/critical.
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect).

set -euo pipefail

SKILL="goldengate"
TASK="heartbeat-monitor"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

STALE_SEC="120"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --stale)   STALE_SEC="${2:?}"; shift 2 ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$STALE_SEC" in
  *[!0-9]*) echo "ERROR: --stale must be an integer (seconds)." >&2
            log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "non-numeric --stale"
            exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "OBSERVE" "heartbeat table health (read-only)"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  echo "ERROR: sqlcl not on PATH; heartbeat monitoring requires the DB connection." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# Capture the SQL output so we can parse the KEYVAL freshness lines for a severity metric.
echo "----- GoldenGate heartbeat status (heartbeat_status.sql via dba_ai_conn) -----" >&2
set +e
HB_OUT="$(connect_db "$SKILL" "$TASK" \
  "DEFINE HB_STALE_SEC=$STALE_SEC
@$SQL_DIR/heartbeat_status.sql")"
HB_RC=$?
set -e
printf '%s\n' "$HB_OUT"

if [ "$HB_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "heartbeat_status.sql failed"
  exit "$EX_CONNECT"
fi

# Parse KEYVAL lines emitted by the SQL.
get_keyval() { printf '%s\n' "$HB_OUT" | grep -Eo "KEYVAL $1=[^ ]+" | head -n1 | sed "s/^KEYVAL $1=//"; }
HB_INSTALLED="$(get_keyval heartbeat_installed)"
MAX_AGE="$(get_keyval max_heartbeat_age_sec)"
OVER="$(get_keyval paths_over_threshold)"

# Severity:
#   not installed -> warning (you have GG but no heartbeat visibility)
#   max age >= 2x stale -> critical ; >= stale -> warning ; else ok
SEV="ok"; SEV_NUM=0
if [ "${HB_INSTALLED:-1}" = "0" ]; then
  SEV="warning"; SEV_NUM=1
elif printf '%s' "${MAX_AGE:-NULL}" | grep -Eq '^[0-9]+$'; then
  if [ "$MAX_AGE" -ge $((STALE_SEC * 2)) ]; then SEV="critical"; SEV_NUM=2
  elif [ "$MAX_AGE" -ge "$STALE_SEC" ]; then SEV="warning"; SEV_NUM=1; fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false heartbeat_installed "${HB_INSTALLED:-unknown}"
emit_metric "$SKILL" "$TASK" "$TIER" false heartbeat_max_age_sec "${MAX_AGE:-NULL}"
emit_metric "$SKILL" "$TASK" "$TIER" false heartbeat_paths_over_threshold "${OVER:-0}"
emit_metric "$SKILL" "$TASK" "$TIER" false heartbeat_severity_numeric "$SEV_NUM"
log_event "$SKILL" "$TASK" "$TIER" false ok installed="${HB_INSTALLED:-unknown}" max_age_sec="${MAX_AGE:-NULL}" stale="$STALE_SEC" severity="$SEV" -- "heartbeat monitor reported"
exit "$EX_OK"
