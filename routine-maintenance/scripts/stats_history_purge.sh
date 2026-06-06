#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE-BY-POLICY | purge optimizer stats history older than retention
#
# stats_history_purge.sh - Purge optimizer stats history / manage its retention on Oracle
# 19c & 23ai (EE; single_instance / Data Guard) by running sql/stats_history_purge.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via connect_db. Run on PRIMARY.
#
# WHY T2 (reversible-by-policy / low-blast-radius): the stats HISTORY (WRI$_OPTSTAT_*) is
# the rollback buffer behind DBMS_STATS.RESTORE_TABLE_STATS. Purging it only removes the
# ability to restore stats older than the retention window; it does NOT touch the CURRENT
# statistics the optimizer uses. The SQL refuses to purge anything newer than the
# retention floor, so a recent "good" snapshot you might RESTORE stays safe. Dry-run is
# DEFAULT (previews); --execute applies.
#
# Idempotent: nothing predating the (oldest-available, retention) boundary -> purge no-op.
# Setting retention to its current value is also a no-op.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   --action purge|set-retention   default purge
#   --retention-days N             retention in DAYS; purge floor (default 31)
#   --execute                      actually act (otherwise dry-run preview only)
#   --dry-run                      force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="stats-history-purge"
TIER="T2"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
ACTION="purge"; RETENTION_DAYS="31"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)            ACTION="${2:?}"; shift 2 ;;
    --retention-days)    RETENTION_DAYS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

ACTION="$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')"
case "$ACTION" in purge|set-retention) : ;; *) echo "ERROR: --action must be purge|set-retention." >&2; exit "$EX_USAGE" ;; esac
case "$RETENTION_DAYS" in *[!0-9]*) echo "ERROR: --retention-days must be an integer." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "optimizer stats-history purge / retention ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$ACTION" = "set-retention" ]; then
    echo "----- [dry-run] would set stats-history retention to ${RETENTION_DAYS}d (no-op if already set) -----" >&2
  else
    echo "----- [dry-run] would PURGE stats history older than ${RETENTION_DAYS}d (never inside the window; no-op if nothing older) -----" >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop action="$ACTION" retention_days="$RETENTION_DAYS" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: stats-history retention is readable over the connection.
stats_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'RET='||DBMS_STATS.GET_STATS_HISTORY_RETENTION FROM dual;" \
    | grep -Eq 'RET=-?[0-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "stats-history retention readable" -- stats_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" retention_days="$RETENTION_DAYS" -- "applying stats-history action"

if ! connect_db "$SKILL" "$TASK" "DEFINE STATS_ACTION=$ACTION
DEFINE STATS_RETENTION_DAYS=$RETENTION_DAYS
@$SQL_DIR/stats_history_purge.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "stats_history_purge.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck (set-retention only): retention now equals requested.
if [ "$ACTION" = "set-retention" ]; then
  stats_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SET HEADING OFF FEEDBACK OFF
SELECT 'RET='||DBMS_STATS.GET_STATS_HISTORY_RETENTION FROM dual;" \
      | grep -Eq "RET=$RETENTION_DAYS( |$)"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "stats-history retention now ${RETENTION_DAYS}d" -- stats_postcheck; then
    exit "$EX_POSTCHECK"
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false stats_action_done 1
log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" -- "stats-history action complete"
exit "$EX_OK"
