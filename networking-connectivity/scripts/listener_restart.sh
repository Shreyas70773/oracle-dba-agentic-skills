#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | restart/start/reload a listener ; --dry-run default ; --execute to act
#
# Listener lifecycle management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Host operation (cannot go through SQLcl MCP, which is restrict-level-4 / no host
# commands) -> mechanism "script". A future custom guarded "oracle-dba-ops" MCP would
# front this as a T2 tool.
#
# Why T2 (reversible): a listener restart briefly interrupts NEW inbound connections
# (established sessions survive); it is recoverable by simply starting it again, so it
# is reversible/low-blast-radius rather than destructive. It is NOT T1 because it does
# mutate a running service.
#
# Subcommands (default: restart):
#   status   (T1, OBSERVE) print `lsnrctl status` ; read-only ; always runs immediately
#   reload   (T2) `lsnrctl reload` ; re-reads listener.ora WITHOUT dropping the endpoint
#            (preferred for config changes ; least disruptive)
#   start    (T2) start the listener if it is down (idempotent: already up -> noop)
#   stop     (T2) stop the listener (use with care: drops the inbound endpoint)
#   restart  (T2) stop (if up) then start ; idempotent end-state = running
#
# Idempotency: `start` on an already-running listener and `restart` that ends running
# both converge to "up" and log outcome=noop / ok without error.
#
# RAC/Grid note: if Oracle Restart or Grid Infrastructure owns the listener, prefer
# `srvctl` (set ODB_USE_SRVCTL=1) so CRS does not auto-restart it underneath you.
#
# Secrets: none needed (lsnrctl/srvctl use OS auth). NEVER pass credentials.
#
# Usage:
#   listener_restart.sh status [--listener LISTENER]
#   listener_restart.sh reload  --listener LISTENER [--execute]
#   listener_restart.sh restart --listener LISTENER [--execute]
#   ODB_USE_SRVCTL=1 listener_restart.sh restart --listener LISTENER [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="networking"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

LSNR="${ODB_LISTENER:-LISTENER}"
USE_SRVCTL="${ODB_USE_SRVCTL:-0}"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-restart}"
case "$SUBCMD" in
  status|reload|start|stop|restart) [ "$#" -gt 0 ] && shift || true ;;
  -h|--help) usage; exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (status|reload|start|stop|restart)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --listener) LSNR="${2:?}"; shift 2 ;;
    --srvctl)   USE_SRVCTL=1; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate listener name (no shell metacharacters / injection).
if ! printf '%s' "$LSNR" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,62}$'; then
  echo "ERROR: --listener '$LSNR' is not a valid listener name." >&2
  log_event "$SKILL" "lsnr-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid listener name"
  exit "$EX_USAGE"
fi

# Pick the control tool.
if [ "$USE_SRVCTL" = "1" ]; then
  CTL_BIN="srvctl"
else
  CTL_BIN="lsnrctl"
fi
if ! command -v "$CTL_BIN" >/dev/null 2>&1; then
  echo "ERROR: '$CTL_BIN' not found on PATH (set ORACLE_HOME/bin)." >&2
  log_event "$SKILL" "lsnr-$SUBCMD" T1 false fail code="$EX_GENERAL" tool="$CTL_BIN" -- "control tool not found"
  exit "$EX_GENERAL"
fi

# is_up: 0 if the listener is currently running.
is_up() {
  if [ "$USE_SRVCTL" = "1" ]; then
    srvctl status listener -l "$LSNR" 2>/dev/null | grep -Eqi 'is running'
  else
    lsnrctl status "$LSNR" >/dev/null 2>&1
  fi
}

do_status() {
  if [ "$USE_SRVCTL" = "1" ]; then srvctl status listener -l "$LSNR"; else lsnrctl status "$LSNR"; fi
}
do_start()  { if [ "$USE_SRVCTL" = "1" ]; then srvctl start listener -l "$LSNR"; else lsnrctl start "$LSNR"; fi; }
do_stop()   { if [ "$USE_SRVCTL" = "1" ]; then srvctl stop  listener -l "$LSNR"; else lsnrctl stop  "$LSNR"; fi; }
do_reload() {
  if [ "$USE_SRVCTL" = "1" ]; then
    # srvctl has no "reload"; the least-disruptive equivalent is lsnrctl reload.
    lsnrctl reload "$LSNR"
  else
    lsnrctl reload "$LSNR"
  fi
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "lsnrctl/srvctl status (read-only)"
  do_status || true
  log_event "$SKILL" "lsnr-status" "$TIER" false ok listener="$LSNR" tool="$CTL_BIN" -- "listener status reported"
  exit "$EX_OK"
fi

# ============================ T2 ACTIONS ===================================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
TASK="lsnr-$SUBCMD"
print_banner "$TIER" "REVERSIBLE" "listener $SUBCMD via $CTL_BIN ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  case "$SUBCMD" in
    reload)  echo "----- [dry-run] would run: $CTL_BIN reload $LSNR -----" >&2 ;;
    start)   echo "----- [dry-run] would run: $CTL_BIN start  $LSNR (noop if already up) -----" >&2 ;;
    stop)    echo "----- [dry-run] would run: $CTL_BIN stop   $LSNR -----" >&2 ;;
    restart) echo "----- [dry-run] would run: $CTL_BIN stop $LSNR (if up) then start $LSNR -----" >&2 ;;
  esac
  if is_up; then echo "(current state: listener '$LSNR' is UP)" >&2; else echo "(current state: listener '$LSNR' is DOWN)" >&2; fi
  log_event "$SKILL" "$TASK" "$TIER" true noop listener="$LSNR" tool="$CTL_BIN" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

case "$SUBCMD" in
  reload)
    if ! is_up; then
      echo "Listener '$LSNR' is down; starting it instead of reload." >&2
      do_start
    else
      do_reload
    fi
    ;;
  start)
    if is_up; then
      log_event "$SKILL" "$TASK" "$TIER" false noop listener="$LSNR" -- "already up; nothing to start"
      echo "Listener '$LSNR' already running (noop)." >&2
      exit "$EX_OK"
    fi
    do_start
    ;;
  stop)
    if ! is_up; then
      log_event "$SKILL" "$TASK" "$TIER" false noop listener="$LSNR" -- "already down; nothing to stop"
      echo "Listener '$LSNR' already stopped (noop)." >&2
      exit "$EX_OK"
    fi
    do_stop
    ;;
  restart)
    is_up && do_stop || echo "Listener '$LSNR' was already down before restart." >&2
    do_start
    ;;
esac

# Postcheck: for everything except an explicit stop, the listener must end UP.
if [ "$SUBCMD" = "stop" ]; then
  postcheck "$SKILL" "$TASK" "$TIER" "listener $LSNR is stopped" -- bash -c '! '"$0"' status --listener '"$LSNR"' >/dev/null 2>&1' || true
  # For stop we accept the action; verifying "down" via is_up:
  if is_up; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" listener="$LSNR" -- "listener still up after stop"
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LSNR" -- "listener stopped"
  exit "$EX_OK"
fi

if ! postcheck "$SKILL" "$TASK" "$TIER" "listener $LSNR is up" -- bash -c "$CTL_BIN status $LSNR >/dev/null 2>&1 || { [ \"$USE_SRVCTL\" = 1 ] && srvctl status listener -l $LSNR 2>/dev/null | grep -qi 'is running'; }"; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false listener_up 1
log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LSNR" tool="$CTL_BIN" -- "listener $SUBCMD complete; endpoint up"
exit "$EX_OK"
