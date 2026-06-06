#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | AWR snapshot interval/retention management + manual snapshot
#
# awr_retention.sh - Manage AWR snapshot retention/interval or take a manual snapshot on
# Oracle 19c & 23ai (EE; single_instance / Data Guard) by running sql/awr_retention.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via connect_db.
#
# REQUIRES Diagnostic Pack licensing. Run on the PRIMARY only (a physical standby reads
# AWR from the primary; snapshot/settings changes belong on the primary).
#
# WHY T2 (reversible / low-blast-radius): MODIFY_SNAPSHOT_SETTINGS changes the retention
# window and snapshot interval (reverse by setting prior values back); CREATE_SNAPSHOT is
# additive. Neither destructively drops data (dropping a snapshot RANGE is out of scope ->
# runbook). Dry-run is DEFAULT (previews the change); --execute applies it.
#
# Idempotent: if retention/interval already equal the requested values the MODIFY is
# skipped (no-op). CREATE_SNAPSHOT is additive and always safe.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   --action settings|snapshot   default settings
#   --retention-days N           desired retention in DAYS (settings action; default 14)
#   --interval-min N             desired snapshot interval in MINUTES (settings; default 30)
#   --execute                    actually act (otherwise dry-run preview only)
#   --dry-run                    force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="awr-retention"
TIER="T2"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
ACTION="settings"; RETENTION_DAYS="14"; INTERVAL_MIN="30"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)            ACTION="${2:?}"; shift 2 ;;
    --retention-days)    RETENTION_DAYS="${2:?}"; shift 2 ;;
    --interval-min)      INTERVAL_MIN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

ACTION="$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')"
case "$ACTION" in settings|snapshot) : ;; *) echo "ERROR: --action must be settings|snapshot." >&2; exit "$EX_USAGE" ;; esac
case "$RETENTION_DAYS$INTERVAL_MIN" in *[!0-9]*) echo "ERROR: retention/interval must be integers." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "AWR retention/interval + manual snapshot ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$ACTION" = "snapshot" ]; then
    echo "----- [dry-run] would run: DBMS_WORKLOAD_REPOSITORY.CREATE_SNAPSHOT() -----" >&2
  else
    echo "----- [dry-run] would set AWR retention=${RETENTION_DAYS}d interval=${INTERVAL_MIN}min (no-op if already set) -----" >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop action="$ACTION" retention_days="$RETENTION_DAYS" interval_min="$INTERVAL_MIN" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: AWR control view is readable (proves Diagnostic Pack + repository present).
awr_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'OK='||COUNT(*) FROM dba_hist_wr_control WHERE dbid=(SELECT dbid FROM v\$database);" \
    | grep -Eq 'OK=[1-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "AWR repository control readable (primary, Diagnostic Pack)" -- awr_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" retention_days="$RETENTION_DAYS" interval_min="$INTERVAL_MIN" -- "applying AWR action"

if ! connect_db "$SKILL" "$TASK" "DEFINE AWR_ACTION=$ACTION
DEFINE AWR_RETENTION_DAYS=$RETENTION_DAYS
DEFINE AWR_INTERVAL_MIN=$INTERVAL_MIN
@$SQL_DIR/awr_retention.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "awr_retention.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck (settings only): retention now equals requested. Snapshot action is additive.
if [ "$ACTION" = "settings" ]; then
  awr_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SET HEADING OFF FEEDBACK OFF
SELECT 'RET='||EXTRACT(DAY FROM retention) FROM dba_hist_wr_control WHERE dbid=(SELECT dbid FROM v\$database);" \
      | grep -Eq "RET=$RETENTION_DAYS( |$)"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "AWR retention now ${RETENTION_DAYS}d" -- awr_postcheck; then
    exit "$EX_POSTCHECK"
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false awr_action_done 1
log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" -- "AWR action complete"
exit "$EX_OK"
