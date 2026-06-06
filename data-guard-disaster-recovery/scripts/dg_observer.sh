#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; start/stop=T2 (--dry-run default ; --execute to act)
#
# Data Guard Fast-Start Failover (FSFO) OBSERVER setup & management for
# Oracle 19c & 23ai, EE, Data Guard.
#
# The observer is a lightweight dgmgrl client process that monitors the primary &
# target standby. Starting/stopping the observer is REVERSIBLE (it changes nothing
# in the databases; it only watches and, IF FSFO is already ENABLED, can later
# initiate an automatic failover). Therefore observer start/stop is T2.
#
# IMPORTANT scope boundary:
#   * ENABLING Fast-Start Failover (ENABLE FAST_START FAILOVER), choosing the FSFO
#     target, and setting the protection posture are TIER-3 -> references/runbooks.md
#     (#fsfo-enable). This script does NOT enable FSFO and refuses to.
#   * Manual FAILOVER / SWITCHOVER are TIER-3 -> runbooks (#failover / #switchover).
#   This script only START/STOP/STATUS of the observer process itself.
#
# HOST/OS operation: dgmgrl observer runs as an OS process; cannot go through the
# SQLcl MCP server. Mechanism "script"; candidate for the guarded oracle-dba-ops MCP.
#
# AUTH: dgmgrl connects via wallet alias only ("dgmgrl /@<alias>"). No plaintext.
#
# Subcommands:
#   status                              (T1) SHOW FAST_START FAILOVER + SHOW OBSERVER. Read-only.
#   start --config-file PATH [--name N] (T2) START OBSERVER as a background process.
#                                       Idempotent: an observer already running for
#                                       this config -> no-op. --dry-run default.
#   stop  [--name N]                    (T2) STOP OBSERVER. Idempotent: none running -> no-op.
#
# --config-file is the observer configuration file (broker observer config / logfile
# location); never a credential. --name optionally names the observer (19c+/21c+).
#
# Usage:
#   dg_observer.sh status
#   dg_observer.sh start --config-file /u01/app/oracle/observer/fsfo.dat [--name OBS1] [--execute]
#   dg_observer.sh stop  [--name OBS1] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

DGMGRL_BIN="${ODB_DGMGRL_BIN:-dgmgrl}"
OBS_LOG_DIR="${ODB_OBSERVER_LOG_DIR:-/var/log/oracle-dba/data-guard}"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|start|stop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|start|stop)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
CONFIG_FILE=""
OBS_NAME=""
CONNECT_ALIAS="$ODB_CONN_NAME"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config-file) CONFIG_FILE="${2:?}"; shift 2 ;;
    --name)        OBS_NAME="${2:?}"; shift 2 ;;
    --connect-alias) CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "observer-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac
if [ -n "$OBS_NAME" ] && ! printf '%s' "$OBS_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,29}$'; then
  echo "ERROR: --name '$OBS_NAME' is not a valid observer name." >&2
  log_event "$SKILL" "observer-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "bad observer name"
  exit "$EX_USAGE"
fi

dgmgrl_run() {
  local cmds="$1"
  local out rc
  set +e
  out="$(printf '%s\n' "$cmds" | "$DGMGRL_BIN" -silent "/@${CONNECT_ALIAS}" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

require_dgmgrl() {
  if ! command -v "$DGMGRL_BIN" >/dev/null 2>&1; then
    echo "ERROR: dgmgrl binary '$DGMGRL_BIN' not found on PATH." >&2
    log_event "$SKILL" "observer-$SUBCMD" "${1:-T2}" "${ODB_DRY_RUN:-true}" fail code="$EX_CONNECT" -- "dgmgrl not found"
    exit "$EX_CONNECT"
  fi
}

# Is an observer process currently running on this host?
observer_running() {
  pgrep -f 'dgmgrl.*START OBSERVER' >/dev/null 2>&1 && return 0
  # Fall back to broker view of registered observers.
  dgmgrl_run "SHOW OBSERVER;" 2>/dev/null | grep -Eqi 'Observer .*Started|Observer.*Name'
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "show FSFO + observer status (read-only)"
  require_dgmgrl "$TIER"
  if ! dgmgrl_run "SHOW FAST_START FAILOVER;
SHOW OBSERVER;"; then
    log_event "$SKILL" "observer-status" "$TIER" false fail code="$EX_CONNECT" -- "dgmgrl observer status failed"
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "observer-status" "$TIER" false ok -- "observer/FSFO status reported"
  exit "$EX_OK"
fi

# ============================ START / STOP (T2) ============================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
require_dgmgrl "$TIER"

if [ "$SUBCMD" = "start" ]; then
  TASK="observer-start"
  print_banner "$TIER" "REVERSIBLE" "START observer (monitoring only; no DB change) ; --dry-run default ; --execute to act"

  if [ -z "$CONFIG_FILE" ]; then
    echo "ERROR: start requires --config-file PATH (observer config/logfile location)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --config-file"
    exit "$EX_USAGE"
  fi
  case "$CONFIG_FILE" in
    */*@*|*password=*|*PASSWORD=*)
      echo "ERROR: --config-file looks like it contains a credential." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext config-file rejected"
      exit "$EX_SECRET" ;;
  esac

  # Idempotency: already running -> no-op.
  if observer_running; then
    echo "[noop] an observer is already running on this host (nothing to start)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "observer already running; idempotent no-op"
    exit "$EX_OK"
  fi

  mkdir -p "$OBS_LOG_DIR" 2>/dev/null || true
  NAME_CLAUSE=""; [ -n "$OBS_NAME" ] && NAME_CLAUSE=" $OBS_NAME"
  START_CMD="START OBSERVER${NAME_CLAUSE} FILE IS '${CONFIG_FILE}' LOGFILE IS '${OBS_LOG_DIR}/observer.log';"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would launch observer (background) via dgmgrl /@$CONNECT_ALIAS -----" >&2
    echo "$START_CMD" >&2
    echo "(observer only WATCHES; it can initiate failover ONLY if FSFO is already ENABLED — that enable is T3/runbook)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop config="$CONFIG_FILE" name="${OBS_NAME:-default}" -- "dry-run preview; --execute to start observer"
    exit "$EX_OK"
  fi

  # Start the observer as a detached background process (it blocks while observing).
  nohup "$DGMGRL_BIN" -silent "/@${CONNECT_ALIAS}" "$START_CMD" \
    >>"$OBS_LOG_DIR/observer.out" 2>&1 &
  OBS_PID=$!
  sleep 2

  observer_start_postcheck() { observer_running; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "observer process running" -- observer_start_postcheck; then
    echo "ERROR: observer did not come up; see $OBS_LOG_DIR/observer.out" >&2
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false observer_pid "$OBS_PID"
  log_event "$SKILL" "$TASK" "$TIER" false ok config="$CONFIG_FILE" name="${OBS_NAME:-default}" pid="$OBS_PID" -- "observer started"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "stop" ]; then
  TASK="observer-stop"
  print_banner "$TIER" "REVERSIBLE" "STOP observer (monitoring only; no DB change) ; --dry-run default ; --execute to act"

  if ! observer_running; then
    echo "[noop] no observer running on this host (nothing to stop)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "no observer running; idempotent no-op"
    exit "$EX_OK"
  fi

  NAME_CLAUSE=""; [ -n "$OBS_NAME" ] && NAME_CLAUSE=" $OBS_NAME"
  STOP_CMD="STOP OBSERVER${NAME_CLAUSE};"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run via dgmgrl /@$CONNECT_ALIAS -----" >&2
    echo "$STOP_CMD" >&2
    echo "(reversible: stopping the observer pauses FSFO monitoring; restart with 'start')" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="${OBS_NAME:-default}" -- "dry-run preview; --execute to stop observer"
    exit "$EX_OK"
  fi

  if ! dgmgrl_run "$STOP_CMD"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="${OBS_NAME:-default}" -- "STOP OBSERVER failed"
    exit "$EX_GENERAL"
  fi
  sleep 2

  observer_stop_postcheck() { ! observer_running; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "observer process stopped" -- observer_stop_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok name="${OBS_NAME:-default}" -- "observer stopped"
  exit "$EX_OK"
fi
