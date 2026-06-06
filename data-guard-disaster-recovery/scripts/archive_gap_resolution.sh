#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | detect=T1 read-only ; nudge=T2 (--dry-run default ; --execute to act)
#
# Archive / redo gap detection + (reversible) resolution for Oracle 19c & 23ai, EE,
# Data Guard. Run this ON THE STANDBY.
#
# What a "gap" is: the standby is missing a contiguous range of archived redo it
# needs to keep applying. Data Guard normally auto-resolves gaps via the FAL
# (Fetch Archive Log) mechanism (fal_server/log_archive_config). This tool:
#   detect                  (T1, OBSERVE) report any gaps + FAL config. Read-only.
#   nudge                   (T2, REVERSIBLE) safe, reversible actions to PROD the
#                           automatic gap-resolution machinery WITHOUT destructive
#                           recovery:
#                             1) re-register the gap by restarting redo transport
#                                from the primary's perspective is NOT done here
#                                (that is on the primary); on the standby we
#                                bounce Redo Apply OFF then ON so the standby
#                                re-requests via FAL, and
#                             2) optionally trigger an explicit FAL fetch by
#                                cycling MRP with USING CURRENT LOGFILE.
#                           These are reversible (apply restarts; no data
#                           destroyed). --dry-run default.
#
# NOT here (T3 -> references/runbooks.md#archive-gap-manual):
#   * Manual RMAN restore of missing archived logs from primary backups and
#     CATALOG/registration of copied logs (touches files / recovery) — runbook.
#   * Any incremental-SCN roll-forward to re-sync a far-behind standby — runbook.
#
# In-DB SQL runs through SQLcl dba_ai_conn (wallet). ALTER DATABASE RECOVER ...
# requires the connection to hold the privilege (granted out of band). No SYSDBA
# default, no plaintext.
#
# Usage:
#   archive_gap_resolution.sh detect
#   archive_gap_resolution.sh nudge [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  detect|nudge) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected detect|nudge)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Helper: capture the gap-detect SQL output once, for parsing KEYVALs.
read_gap_state() { connect_db "$SKILL" "$1" "@$SQL_DIR/archive_gap_detect.sql"; }
kv() { printf '%s\n' "$1" | grep -Eo "KEYVAL $2=[^ ]+" | head -n1 | cut -d= -f2- ; }

# ============================ DETECT (T1) ==================================
if [ "$SUBCMD" = "detect" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "detect archive/redo gaps (read-only)"
  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "gap-detect" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
    exit "$EX_CONNECT"
  fi
  OUT="$(read_gap_state gap-detect)" || { exit "$EX_CONNECT"; }
  printf '%s\n' "$OUT"
  GAPS="$(kv "$OUT" gap_count)"
  emit_metric "$SKILL" "gap-detect" "$TIER" false archive_gap_count "${GAPS:-NULL}"
  log_event "$SKILL" "gap-detect" "$TIER" false ok gaps="${GAPS:-NULL}" -- "gap detection reported"
  exit "$EX_OK"
fi

# ============================ NUDGE (T2) ===================================
TIER="T2"
TASK="gap-nudge"
print_banner "$TIER" "REVERSIBLE" "nudge gap auto-resolution (restart apply) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Read current state: must be a standby, and there must be a gap to act on.
OUT="$(read_gap_state "$TASK")" || { exit "$EX_CONNECT"; }
ROLE="$(kv "$OUT" database_role)"
GAPS="$(kv "$OUT" gap_count)"
FAL="$(kv "$OUT" fal_server)"

if [ "$ROLE" != "PHYSICAL" ] && ! printf '%s' "$ROLE" | grep -qi 'STANDBY'; then
  echo "ERROR: 'nudge' must run on a PHYSICAL STANDBY (role reported: ${ROLE:-unknown})." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" role="${ROLE:-unknown}" -- "not a standby"
  exit "$EX_PRECHECK"
fi

# Idempotency: no gap -> nothing to do.
if [ "${GAPS:-0}" = "0" ]; then
  echo "[noop] no archive gap detected (gap_count=0); apply machinery is healthy." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop gaps=0 -- "no gap; idempotent no-op"
  exit "$EX_OK"
fi

echo "Detected gap_count=$GAPS ; fal_server=${FAL:-UNSET}" >&2
if [ -z "$FAL" ] || [ "$FAL" = "UNSET" ]; then
  echo "WARNING: fal_server is not set — automatic FAL fetch may not work. Restarting" >&2
  echo "         apply re-requests redo via log_archive_config; if the gap persists," >&2
  echo "         escalate to references/runbooks.md#archive-gap-manual (T3)." >&2
fi

# The reversible nudge: stop Redo Apply, then restart it with real-time apply.
# Stopping/starting MRP does NOT destroy data; on restart the standby re-requests
# any missing redo. This is why it is T2 (reversible) not T3.
STOP_SQL="ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL;"
START_SQL="ALTER DATABASE RECOVER MANAGED STANDBY DATABASE DISCONNECT FROM SESSION USING CURRENT LOGFILE;"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run on dba_ai_conn (standby), in order -----" >&2
  echo "$STOP_SQL" >&2
  echo "$START_SQL" >&2
  echo "(reversible: this restarts Redo Apply so the standby re-requests missing redo via FAL)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop gaps="$GAPS" -- "dry-run preview; --execute to restart apply and nudge FAL"
  exit "$EX_OK"
fi

# EXECUTE: stop then start apply.
if ! connect_db "$SKILL" "$TASK" "$STOP_SQL"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "could not cancel managed recovery"
  exit "$EX_GENERAL"
fi
if ! connect_db "$SKILL" "$TASK" "$START_SQL"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "could not restart managed recovery"
  exit "$EX_GENERAL"
fi

# Postcheck: MRP is running again (apply re-established). The gap may take time to
# close, so we verify apply is UP, not that the gap is already 0.
gap_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM v\$managed_standby WHERE process LIKE 'MRP%' AND status IN ('APPLYING_LOG','WAIT_FOR_LOG','WAIT_FOR_GAP');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "Redo Apply (MRP) running after nudge" -- gap_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok gaps_before="$GAPS" -- "apply restarted; FAL re-requesting missing redo (monitor with 'detect')"
exit "$EX_OK"
