#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only listener status monitor (self-executes freely)
#
# Listener status monitoring (L1). Host-level: runs `lsnrctl status` (and optional tnsping)
# under the Oracle/Grid owner. Read-only — never starts/stops/reloads the listener (that is
# the gated runbook references/runbooks.md#listener-restart). Parses READY service handlers,
# emits metrics, and exits non-zero only on a usage error; a DOWN listener is reported as a
# finding (and reflected in the listener_up metric) but does not crash the monitor.
#
# Host commands cannot go through SQLcl MCP; this is a host-side check by design.
# Runs on Oracle 19c and 23ai, Enterprise Edition. Idempotent (read-only).
#
# Usage:
#   check_listener.sh [--listener NAME] [--tnsping ALIAS] [--help]
#     --listener NAME  Listener name to query (default: LISTENER).
#     --tnsping ALIAS  Optionally tnsping this alias/service for end-to-end reachability.
#
# Exit codes: 0 ok (incl. listener-down finding), 2 usage, 3 precheck (lsnrctl not found).

set -euo pipefail

SKILL="monitoring"
TASK="listener-status-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

LISTENER_NAME="LISTENER"
TNSPING_ALIAS=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--listener NAME] [--tnsping ALIAS] [--help]
  --listener NAME  Listener to query with lsnrctl status (default $LISTENER_NAME).
  --tnsping ALIAS  Also tnsping this alias for end-to-end reachability.
  Read-only (T1). Host-level (lsnrctl/tnsping). Never starts/stops the listener;
  to restart see references/runbooks.md#listener-restart (T3, human-gated).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --listener) LISTENER_NAME="${2:?value required}"; shift 2 ;;
    --tnsping)  TNSPING_ALIAS="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only listener status report"

if ! command -v lsnrctl >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "lsnrctl not found on PATH (set ORACLE_HOME/bin); cannot check listener"
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LISTENER_NAME" -- "collecting listener status (read-only)"

set +e
STATUS_OUT="$(lsnrctl status "$LISTENER_NAME" 2>&1)"
lsnr_rc=$?
set -e

printf '%s\n' "$STATUS_OUT"

# READY service-handler count is the health signal. "status READY" lines per handler.
ready_count="$(printf '%s\n' "$STATUS_OUT" | grep -ci 'status READY' || true)"
[ -z "$ready_count" ] && ready_count=0

listener_up=0
if [ "$lsnr_rc" -eq 0 ] && printf '%s\n' "$STATUS_OUT" | grep -qi 'The command completed successfully'; then
  listener_up=1
fi

emit_metric "$SKILL" "$TASK" "$TIER" false listener_up "$listener_up"
emit_metric "$SKILL" "$TASK" "$TIER" false listener_ready_services "$ready_count"

findings=0
if [ "$listener_up" -ne 1 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=listener_down listener="$LISTENER_NAME" rc="$lsnr_rc" -- "listener is DOWN / not responding; see references/runbooks.md#listener-restart"
  findings=$((findings + 1))
elif [ "$ready_count" -eq 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=no_ready_services listener="$LISTENER_NAME" -- "listener up but NO READY service handlers (instances not registered); ALTER SYSTEM REGISTER, see runbooks.md#listener-restart"
  findings=$((findings + 1))
fi

# Optional end-to-end reachability via tnsping.
if [ -n "$TNSPING_ALIAS" ] && command -v tnsping >/dev/null 2>&1; then
  set +e
  TNS_OUT="$(tnsping "$TNSPING_ALIAS" 2>&1)"
  tns_rc=$?
  set -e
  printf '%s\n' "$TNS_OUT"
  if [ "$tns_rc" -eq 0 ] && printf '%s\n' "$TNS_OUT" | grep -qi '^OK'; then
    emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 1
  else
    emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 0
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=tnsping_failed alias="$TNSPING_ALIAS" -- "tnsping to alias failed; service may be unreachable"
    findings=$((findings + 1))
  fi
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "listener status report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "listener status report complete; listener up with READY services"
fi

exit "$EX_OK"
