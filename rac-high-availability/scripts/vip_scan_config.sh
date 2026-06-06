#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; start/stop/modify=T2 (--dry-run default ; --execute to act)
#
# vip_scan_config.sh - Inspect and operate node VIPs and the SCAN / SCAN listeners
# via Grid Infrastructure srvctl. Automation here is intentionally PARTIAL: the
# REVERSIBLE runtime operations (status, stop/start a VIP or SCAN, modify the
# SCAN listener endpoint/port) are automated at T2; the STRUCTURAL operations
# (adding a brand-new node VIP, changing the SCAN name/VIP addresses, re-running
# srvctl add scan) are T3 and live in references/runbooks.md#vip-scan-structural.
#
# Mechanism: "script" (host/OS). srvctl is a host binary -> CANNOT run through the
# SQLcl MCP server (restrict level 4). Candidate for a future guarded
# "oracle-dba-ops" MCP. DNS / GNS / network team changes are out of band.
#
# Subcommands:
#   status                         (T1) show node VIPs, SCAN config, SCAN listeners. Read-only.
#   vip-stop   -n <node>           (T2) stop the node VIP on <node>  (its services move away)
#   vip-start  -n <node>           (T2) start the node VIP on <node>
#   scan-stop                      (T2) stop ALL SCAN listeners (clients fall back to remaining endpoints)
#   scan-start                     (T2) start ALL SCAN listeners
#   scan-modify-port -p <port>     (T2) change the SCAN listener PORT (reversible: set it back)
#
# Idempotency: starting an already-running VIP/SCAN -> NOOP; stopping a stopped one -> NOOP;
#              modifying the SCAN port to its current value -> NOOP.
#
# Usage:
#   vip_scan_config.sh status
#   vip_scan_config.sh vip-stop  -n racnode1 [--execute]
#   vip_scan_config.sh scan-modify-port -p 1521 [--execute]
#
# Secrets: none on argv. srvctl uses OS/Grid-owner auth. 19c & 23ai EE: syntax identical.
# Exit codes: see _common conventions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
ODB_SRVCTL_BIN="${ODB_SRVCTL_BIN:-srvctl}"
RUNBOOK=".claude/skills/oracle-dba/rac-high-availability/references/runbooks.md#vip-scan-structural"

NODE=""
PORT=""

usage() {
  cat >&2 <<EOF
Usage: $0 <status|vip-stop|vip-start|scan-stop|scan-start|scan-modify-port> [opts] [--dry-run|--execute]
  status                       read-only: node VIPs, SCAN config, SCAN listeners (T1)
  vip-stop   -n <node>         stop a node VIP (T2)
  vip-start  -n <node>         start a node VIP (T2)
  scan-stop                    stop all SCAN listeners (T2)
  scan-start                   start all SCAN listeners (T2)
  scan-modify-port -p <port>   change SCAN listener port (T2; reversible)
NOTE: adding a NEW node VIP or changing the SCAN NAME/VIP set is STRUCTURAL (T3) -> see
      $RUNBOOK
EOF
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|vip-stop|vip-start|scan-stop|scan-start|scan-modify-port) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD'." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    -n) NODE="${2:?}"; shift 2 ;;
    -p) PORT="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_node() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$'; }
valid_port() { printf '%s' "$1" | grep -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

srvctl_present() { command -v "$ODB_SRVCTL_BIN" >/dev/null 2>&1; }
if ! srvctl_present; then
  log_event "$SKILL" "vipscan-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_CONNECT" -- "srvctl '$ODB_SRVCTL_BIN' not found"
  exit "$EX_CONNECT"
fi

vip_running() {
  local out
  set +e
  out="$("$ODB_SRVCTL_BIN" status vip -n "$NODE" 2>&1)"
  set -e
  printf '%s\n' "$out" | grep -Eiq "is running"
}
scan_running() {
  # Match ONLY the running state. A SCAN that is 'enabled' but stopped must NOT
  # count as running, or scan-start would short-circuit to a false [noop] and the
  # scan-start postcheck would falsely pass while the SCAN listener is actually down.
  # Behaviour-equivalent to vip_scan_config.ps1 Test-ScanRunning.
  local out
  set +e
  out="$("$ODB_SRVCTL_BIN" status scan 2>&1)"
  set -e
  printf '%s\n' "$out" | grep -Eiq "is running"
}
current_scan_port() {
  # Parse "SCAN Listener LISTENER_SCAN1 exists. Port: TCP:1521"
  "$ODB_SRVCTL_BIN" config scan_listener 2>/dev/null | grep -Eo 'TCP:[0-9]+' | head -1 | cut -d: -f2
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "node VIPs + SCAN config/listeners (read-only)"
  set +e
  echo "----- srvctl config scan -----" >&2
  "$ODB_SRVCTL_BIN" config scan 2>&1 | _odb_redact
  echo "----- srvctl status scan -----" >&2
  "$ODB_SRVCTL_BIN" status scan 2>&1 | _odb_redact
  echo "----- srvctl config scan_listener -----" >&2
  "$ODB_SRVCTL_BIN" config scan_listener 2>&1 | _odb_redact
  echo "----- srvctl status scan_listener -----" >&2
  "$ODB_SRVCTL_BIN" status scan_listener 2>&1 | _odb_redact
  set -e
  if [ -n "$NODE" ] && valid_node "$NODE"; then
    set +e
    echo "----- srvctl config vip -n $NODE -----" >&2
    "$ODB_SRVCTL_BIN" config vip -n "$NODE" 2>&1 | _odb_redact
    echo "----- srvctl status vip -n $NODE -----" >&2
    "$ODB_SRVCTL_BIN" status vip -n "$NODE" 2>&1 | _odb_redact
    set -e
  fi
  log_event "$SKILL" "vipscan-status" "$TIER" false ok -- "VIP/SCAN status reported"
  exit "$EX_OK"
fi

# ============================ T2 actions ===================================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

case "$SUBCMD" in
  vip-stop|vip-start)
    { [ -z "$NODE" ] || ! valid_node "$NODE"; } && { echo "ERROR: -n <node> required and must be valid." >&2; log_event "$SKILL" "vipscan-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid -n"; exit "$EX_USAGE"; }
    ;;
  scan-modify-port)
    { [ -z "$PORT" ] || ! valid_port "$PORT"; } && { echo "ERROR: -p <port> required (1-65535)." >&2; log_event "$SKILL" "vipscan-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid -p"; exit "$EX_USAGE"; }
    ;;
esac

case "$SUBCMD" in
  vip-stop)
    TASK="vip-stop"
    print_banner "$TIER" "REVERSIBLE" "srvctl stop vip -n $NODE ; --dry-run default, --execute (undo: vip-start)"
    if ! vip_running; then
      echo "[noop] VIP on $NODE already stopped." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop node="$NODE" -- "VIP already down; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN stop vip -n $NODE -----" >&2
      echo "(reversible: $0 vip-start -n $NODE --execute)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop node="$NODE" -- "dry-run preview; --execute to stop VIP"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" stop vip -n "$NODE" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" node="$NODE" -- "srvctl stop vip failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_v() { ! vip_running; }
    postcheck "$SKILL" "$TASK" "$TIER" "VIP on $NODE stopped" -- verify_v || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok node="$NODE" -- "VIP stopped; undo via vip-start"
    exit "$EX_OK"
    ;;

  vip-start)
    TASK="vip-start"
    print_banner "$TIER" "REVERSIBLE" "srvctl start vip -n $NODE ; --dry-run default, --execute (undo: vip-stop)"
    if vip_running; then
      echo "[noop] VIP on $NODE already running." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop node="$NODE" -- "VIP already up; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN start vip -n $NODE -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop node="$NODE" -- "dry-run preview; --execute to start VIP"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" start vip -n "$NODE" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" node="$NODE" -- "srvctl start vip failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_v() { vip_running; }
    postcheck "$SKILL" "$TASK" "$TIER" "VIP on $NODE running" -- verify_v || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok node="$NODE" -- "VIP started; undo via vip-stop"
    exit "$EX_OK"
    ;;

  scan-stop)
    TASK="scan-stop"
    print_banner "$TIER" "REVERSIBLE" "srvctl stop scan_listener + stop scan ; --dry-run default, --execute (undo: scan-start)"
    if ! scan_running; then
      echo "[noop] SCAN already stopped." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "SCAN already down; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN stop scan_listener ; $ODB_SRVCTL_BIN stop scan -----" >&2
      echo "(reversible: $0 scan-start --execute)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to stop SCAN"
      exit "$EX_OK"
    fi
    # Capture EACH pipeline's rc explicitly: PIPESTATUS only reflects the LAST pipeline,
    # so a failed 'stop scan_listener' would otherwise be masked by a succeeding 'stop scan'.
    set +e
    "$ODB_SRVCTL_BIN" stop scan_listener 2>&1 | _odb_redact
    sl_rc=${PIPESTATUS[0]}
    "$ODB_SRVCTL_BIN" stop scan 2>&1 | _odb_redact
    s_rc=${PIPESTATUS[0]}
    set -e
    rc=$(( sl_rc != 0 ? sl_rc : s_rc ))
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" scan_listener_rc="$sl_rc" scan_rc="$s_rc" -- "srvctl stop scan failed (rc=$rc)"; exit "$EX_GENERAL"; }
    log_event "$SKILL" "$TASK" "$TIER" false ok -- "SCAN stopped; undo via scan-start"
    exit "$EX_OK"
    ;;

  scan-start)
    TASK="scan-start"
    print_banner "$TIER" "REVERSIBLE" "srvctl start scan + start scan_listener ; --dry-run default, --execute (undo: scan-stop)"
    if scan_running; then
      echo "[noop] SCAN already running." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "SCAN already up; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN start scan ; $ODB_SRVCTL_BIN start scan_listener -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to start SCAN"
      exit "$EX_OK"
    fi
    # Capture EACH pipeline's rc explicitly (PIPESTATUS only reflects the LAST pipeline):
    # a failed 'start scan' must not be masked by a succeeding 'start scan_listener'.
    set +e
    "$ODB_SRVCTL_BIN" start scan 2>&1 | _odb_redact
    s_rc=${PIPESTATUS[0]}
    "$ODB_SRVCTL_BIN" start scan_listener 2>&1 | _odb_redact
    sl_rc=${PIPESTATUS[0]}
    set -e
    rc=$(( s_rc != 0 ? s_rc : sl_rc ))
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" scan_rc="$s_rc" scan_listener_rc="$sl_rc" -- "srvctl start scan failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_s() { scan_running; }
    postcheck "$SKILL" "$TASK" "$TIER" "SCAN running" -- verify_s || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok -- "SCAN started; undo via scan-stop"
    exit "$EX_OK"
    ;;

  scan-modify-port)
    TASK="scan-modify-port"
    print_banner "$TIER" "REVERSIBLE" "srvctl modify scan_listener -p $PORT ; --dry-run default, --execute (undo: set old port)"
    CUR="$(current_scan_port || true)"
    if [ -n "$CUR" ] && [ "$CUR" = "$PORT" ]; then
      echo "[noop] SCAN listener already on port $PORT." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop port="$PORT" -- "SCAN port already set; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN modify scan_listener -p TCP:$PORT ; (then restart scan_listener) -----" >&2
      echo "(current port: ${CUR:-unknown}; reversible: re-run with -p $CUR)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop port="$PORT" old_port="${CUR:-unknown}" -- "dry-run preview; --execute to change SCAN port"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" modify scan_listener -p "TCP:$PORT" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    # SCAN listener must be bounced to pick up the new endpoint.
    [ "$rc" -eq 0 ] && { "$ODB_SRVCTL_BIN" stop scan_listener 2>&1 | _odb_redact; "$ODB_SRVCTL_BIN" start scan_listener 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; }
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" port="$PORT" -- "srvctl modify scan_listener failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_port() { [ "$(current_scan_port)" = "$PORT" ]; }
    postcheck "$SKILL" "$TASK" "$TIER" "SCAN listener on port $PORT" -- verify_port || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok port="$PORT" old_port="${CUR:-unknown}" -- "SCAN port changed; undo by re-running with old port"
    exit "$EX_OK"
    ;;
esac
