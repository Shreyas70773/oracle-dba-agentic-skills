#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | enable/disable the auto optimizer stats autotask ; --dry-run default ; --execute to act
#
# Toggle the "auto optimizer stats collection" autotask client for Oracle 19c & 23ai,
# EE, single_instance / Data Guard. THIS WRAPPER is the only sanctioned entry point —
# never @ sql/autotask_stats_set.sql directly.
#
# REVERSIBLE: re-run with the opposite --state to flip back. DISABLE stops automatic
# stats gathering (a latent performance regression), so this is gated at T2: --dry-run
# is the DEFAULT (previews current-vs-desired state, noop if already in state); --execute
# is required to change it.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   autotask_stats_set.sh --state ENABLE|DISABLE [--execute]
#     --state S   ENABLE or DISABLE (required).
#     --execute   Actually toggle. Without it, dry-run preview only.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 4 connect, 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="autotask-stats-set"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/autotask_stats_set.sql"
CLIENT="auto optimizer stats collection"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
STATE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --state)   STATE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

STATE="$(printf '%s' "$STATE" | tr '[:lower:]' '[:upper:]')"
print_banner "$TIER" "REVERSIBLE" "set auto-stats autotask state=$STATE ; --dry-run default ; --execute to act"

case "$STATE" in ENABLE|DISABLE) : ;; *) echo "ERROR: --state must be ENABLE or DISABLE." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid state"; exit "$EX_USAGE" ;; esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

CUR_SQL="SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT status FROM dba_autotask_client WHERE client_name='$CLIENT';"
read_current() { connect_db "$SKILL" "$TASK" "$CUR_SQL" | grep -Eo 'ENABLED|DISABLED' | head -1; }

# Desired terminal status for comparison.
WANT="ENABLED"; [ "$STATE" = "DISABLE" ] && WANT="DISABLED"

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  set +e
  CUR="$(read_current)"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" true fail code="$EX_CONNECT" -- "dry-run status read failed"
    exit "$EX_CONNECT"
  fi
  echo "[dry-run] current autotask status: ${CUR:-UNKNOWN} ; desired: $WANT" >&2
  if [ "${CUR:-}" = "$WANT" ]; then
    echo "[dry-run] already in desired state -> would NOOP." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop state="$STATE" current="${CUR:-UNKNOWN}" -- "dry-run: already $WANT; would noop"
  else
    echo "[dry-run] WOULD call DBMS_AUTO_TASK_ADMIN.$STATE(client_name=>'$CLIENT'). Re-run with --execute." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop state="$STATE" current="${CUR:-UNKNOWN}" -- "dry-run preview; --execute to toggle"
  fi
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok state="$STATE" -- "setting auto-stats autotask state"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE AUTOSTATS_STATE=$STATE
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" state="$STATE" -- "autotask_stats_set.sql failed"
  exit "$rc"
fi

# Postcheck: resulting client status equals desired.
ats_postcheck() { [ "$(read_current)" = "$WANT" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "autotask status now $WANT" -- ats_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok state="$STATE" result="$WANT" -- "auto-stats autotask set; status verified"
exit "$EX_OK"
