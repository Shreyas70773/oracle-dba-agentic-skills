#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | terminate ONE blocking/runaway session ; --dry-run default ; --execute to act
#
# Kill / disconnect ONE Oracle session for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. THIS WRAPPER is the only sanctioned entry point —
# never @ sql/kill_session.sql directly (that bypasses every gate below).
#
# "Reversible" here means: killing a session ROLLS BACK its uncommitted work
# (atomicity preserved) and the app can reconnect/retry — committed data is
# untouched. It is NOT structural/destructive. Gated at T2: --dry-run is the
# DEFAULT (previews the exact SID,SERIAL#,username it WOULD kill and exits noop);
# --execute is required to actually issue ALTER SYSTEM KILL/DISCONNECT.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   kill_session.sh --sid <SID> --serial <SERIAL#> [--mode IMMEDIATE|MARK] [--execute]
#     --sid N        Target session SID (integer, required).
#     --serial N     Target session SERIAL# (integer, required).
#     --mode M       IMMEDIATE -> ALTER SYSTEM KILL ... IMMEDIATE (default)
#                    MARK      -> ALTER SYSTEM DISCONNECT ... IMMEDIATE (post-transaction)
#     --execute      Actually kill. Without it, dry-run preview only.
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#             5 dry-run guard, 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="kill-session"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/kill_session.sql"
RUNBOOK="references/runbooks.md#kill-session-escalation"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
SID=""
SERIAL=""
MODE="IMMEDIATE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --sid)     SID="${2:?value required}"; shift 2 ;;
    --serial)  SERIAL="${2:?value required}"; shift 2 ;;
    --mode)    MODE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "kill session sid=$SID serial=$SERIAL mode=$MODE ; --dry-run default ; --execute to act"

# Validate SID / SERIAL# are integers (prevents injection via DEFINE).
case "$SID"    in ''|*[!0-9]*) echo "ERROR: --sid must be a positive integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid --sid"; exit "$EX_USAGE" ;; esac
case "$SERIAL" in ''|*[!0-9]*) echo "ERROR: --serial must be a positive integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid --serial"; exit "$EX_USAGE" ;; esac
MODE="$(printf '%s' "$MODE" | tr '[:lower:]' '[:upper:]')"
case "$MODE" in IMMEDIATE|MARK) : ;; *) echo "ERROR: --mode must be IMMEDIATE or MARK." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid --mode"; exit "$EX_USAGE" ;; esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# Read-only target lookup, reused by dry-run preview and the precheck.
# Emits exactly: COUNT|USERNAME|STATUS  for the matching live USER session(s).
TARGET_SQL="SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT COUNT(*)||'|'||NVL(MAX(username),'(none)')||'|'||NVL(MAX(status),'(none)')
FROM v\$session
WHERE sid=$SID AND serial#=$SERIAL AND type='USER';"

lookup_target() { connect_db "$SKILL" "$TASK" "$TARGET_SQL"; }

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] resolving target session sid=$SID serial=$SERIAL (mode=$MODE) -----" >&2
  set +e
  INFO="$(lookup_target)"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" true fail code="$EX_CONNECT" -- "dry-run lookup failed"
    exit "$EX_CONNECT"
  fi
  ROW="$(printf '%s\n' "$INFO" | grep -E '^[0-9]+\|' | head -1)"
  CNT="${ROW%%|*}"; REST="${ROW#*|}"; UNAME="${REST%%|*}"
  if [ -z "${CNT:-}" ] || [ "${CNT:-0}" = "0" ]; then
    echo "[dry-run] NO live USER session matches sid=$SID serial=$SERIAL (already gone or SID reused). Would NOOP." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop sid="$SID" serial="$SERIAL" -- "dry-run: no matching live USER session; would noop"
    exit "$EX_OK"
  fi
  if [ "$MODE" = "MARK" ]; then
    echo "[dry-run] WOULD issue: ALTER SYSTEM DISCONNECT SESSION '$SID,$SERIAL' IMMEDIATE" >&2
  else
    echo "[dry-run] WOULD issue: ALTER SYSTEM KILL SESSION '$SID,$SERIAL' IMMEDIATE" >&2
  fi
  echo "[dry-run] target user=$UNAME (mode=$MODE). Re-run with --execute to terminate it." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop sid="$SID" serial="$SERIAL" user="$UNAME" mode="$MODE" -- "dry-run preview; --execute to kill"
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
# Precheck: exactly ONE live USER session matches sid+serial.
ks_precheck() {
  local info row cnt
  info="$(lookup_target)" || return 1
  row="$(printf '%s\n' "$info" | grep -E '^[0-9]+\|' | head -1)"
  cnt="${row%%|*}"
  [ "${cnt:-0}" = "1" ]
}
if ! precheck "$SKILL" "$TASK" "$TIER" "exactly one live USER session sid=$SID serial=$SERIAL" -- ks_precheck; then
  echo "ERROR: precheck did not find exactly one live USER session for sid=$SID serial=$SERIAL." >&2
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok sid="$SID" serial="$SERIAL" mode="$MODE" -- "killing session"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE K_SID=$SID
DEFINE K_SERIAL=$SERIAL
DEFINE K_MODE=$MODE
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" sid="$SID" serial="$SERIAL" -- "kill_session.sql failed"
  exit "$rc"
fi

# Postcheck: the session is gone or marked KILLED.
ks_postcheck() {
  connect_db "$SKILL" "$TASK" "SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT 'STILL_ACTIVE' FROM v\$session
WHERE sid=$SID AND serial#=$SERIAL AND status NOT IN ('KILLED');" \
    | grep -qiv 'STILL_ACTIVE'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "session sid=$SID serial=$SERIAL KILLED/GONE" -- ks_postcheck; then
  echo "WARN: session may still be active (PMON may still be cleaning up). See runbook: $RUNBOOK" >&2
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok sid="$SID" serial="$SERIAL" mode="$MODE" -- "session terminated (KILLED/GONE)"
exit "$EX_OK"
