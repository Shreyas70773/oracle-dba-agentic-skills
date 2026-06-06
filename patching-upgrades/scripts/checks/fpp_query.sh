#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Fleet Patching & Provisioning (FPP) inventory via rhpctl query ; self-executes freely
#
# fpp_query.sh - L1 observability for Fleet Patching & Provisioning (FPP, formerly Rapid
# Home Provisioning). Runs ONLY rhpctl `query` subcommands (read-only): the image
# catalogue, working copies, registered targets/clients, series, roles, and job history.
# It NEVER imports an image, adds/moves/upgrades a working copy, or runs `rhpctl move`/
# `add workingcopy`/`upgrade` - those provisioning/patch operations are TIER 3 and live in
# references/runbooks.md#fpp.
#
# rhpctl is a Grid Infrastructure host tool (cannot go through SQLcl MCP) -> .sh/.ps1
# mechanism (will later front a guarded oracle-dba-ops MCP). Read-only & idempotent.
#
# Usage:
#   fpp_query.sh [--rhpctl PATH] [--client NAME] [--help]
#     --rhpctl PATH   path to rhpctl (default: $ORACLE_HOME/bin/rhpctl, else `rhpctl` on PATH).
#     --client NAME   restrict working-copy/target query to one FPP client.
# Exit codes: 0 ok, 2 usage, 3 precheck (rhpctl missing). Query failures are surfaced.

set -euo pipefail

SKILL="patching"
TASK="fpp-query-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

RHPCTL="${ODB_RHPCTL:-}"
CLIENT=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--rhpctl PATH] [--client NAME]
  --rhpctl PATH   rhpctl binary (default \$ORACLE_HOME/bin/rhpctl or rhpctl on PATH).
  --client NAME   restrict to one FPP client.
  --help          Show this help.
Read-only (T1): only 'rhpctl query ...' is run. Provisioning/patch ops are T3 (runbook #fpp).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --rhpctl) RHPCTL="${2:?value required}"; shift 2 ;;
    --client) CLIENT="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only FPP inventory (rhpctl query)"

# Resolve rhpctl.
if [ -z "$RHPCTL" ]; then
  if [ -n "${ORACLE_HOME:-}" ] && [ -x "$ORACLE_HOME/bin/rhpctl" ]; then
    RHPCTL="$ORACLE_HOME/bin/rhpctl"
  elif command -v rhpctl >/dev/null 2>&1; then
    RHPCTL="rhpctl"
  fi
fi
if [ -z "$RHPCTL" ] || { ! command -v "$RHPCTL" >/dev/null 2>&1 && [ ! -x "$RHPCTL" ]; }; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "rhpctl not found; is this an FPP server/client with GI?"
  exit "$EX_PRECHECK"
fi

run_q() {  # $* = rhpctl query args ; echoes redacted output, never fatal
  local label="$1"; shift
  echo "=== rhpctl query $label ===" >&2
  set +e
  "$RHPCTL" query "$@" 2>&1 | _odb_redact
  local rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}

log_event "$SKILL" "$TASK" "$TIER" false ok rhpctl="$RHPCTL" client="${CLIENT:-ALL}" -- "collecting FPP inventory (read-only)"

# Each query is best-effort: an FPP server has all of these; a client has a subset.
run_q "server"      server            || true
run_q "image"       image             || true
run_q "imagetype"   imagetype         || true
run_q "series"      series            || true
run_q "role"        role              || true
if [ -n "$CLIENT" ]; then
  run_q "client $CLIENT"        client       -client "$CLIENT" || true
  run_q "workingcopy (client)"  workingcopy  -client "$CLIENT" || true
else
  run_q "client"       client       || true
  run_q "workingcopy"  workingcopy  || true
fi
run_q "audit (recent FPP jobs)" audit || true

# Count working copies for a metric (best-effort parse).
set +e
WC_COUNT="$("$RHPCTL" query workingcopy 2>/dev/null | grep -ciE 'working copy|workingcopy' || true)"
set -e
[ -n "${WC_COUNT:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false fpp_working_copies "$WC_COUNT"

log_event "$SKILL" "$TASK" "$TIER" false ok -- "FPP inventory report complete (read-only). Provisioning/patch is T3: runbook #fpp"
exit "$EX_OK"
