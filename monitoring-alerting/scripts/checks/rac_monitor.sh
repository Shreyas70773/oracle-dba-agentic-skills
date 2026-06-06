#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only RAC node / clusterware monitor (self-executes freely)
#
# RAC node & instance monitoring (L1, host/clusterware half). Host-level: wraps
#   crsctl status resource -t    (node, VIP, SCAN, ASM, listener, DB instance resources)
#   srvctl status database -d ... (per-instance running state)
#   srvctl status asm / scan      (storage + SCAN listener)
# Read-only — uses ONLY `status` verbs, never start/stop/relocate (those are the gated
# runbook references/runbooks.md#rac-node-recovery). Complements the in-DB
# check_rac_instance.sh which sees GV$INSTANCE but not the clusterware layer.
#
# Host commands cannot go through SQLcl MCP; this is a host-side check by design. Run as the
# Grid Infrastructure / crs owner. Runs on Oracle 19c and 23ai GI. Idempotent (read-only).
#
# Usage:
#   rac_monitor.sh [--db DB_UNIQUE_NAME] [--help]
#     --db NAME  Run `srvctl status database -d NAME` for per-instance detail.
#
# Exit codes: 0 ok (incl. findings), 2 usage, 3 precheck (crsctl not found).

set -euo pipefail

SKILL="monitoring"
TASK="rac-node-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

DB_UNIQUE_NAME=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--db DB_UNIQUE_NAME] [--help]
  --db NAME  Also report srvctl status database -d NAME (per-instance running state).
  Read-only (T1). Host clusterware (crsctl/srvctl) STATUS only. Never starts/stops resources;
  for node/instance recovery see references/runbooks.md#rac-node-recovery (T3, human-gated).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --db) DB_UNIQUE_NAME="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only RAC node/clusterware report"

if ! command -v crsctl >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "crsctl not found on PATH (set Grid Infrastructure bin); cannot check clusterware"
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting RAC node/clusterware status (read-only)"

# ---- cluster up? ----------------------------------------------------------
set +e
CLUSTER_OUT="$(crsctl check cluster -all 2>&1)"
crsctl check crs >/dev/null 2>&1
crs_local_rc=$?
RES_OUT="$(crsctl status resource -t 2>&1)"
set -e

printf '%s\n' "$CLUSTER_OUT"
printf '%s\n' "$RES_OUT"

# Count OFFLINE resources (excluding intentionally-offline policy-managed ones is out of
# scope here; any OFFLINE target is surfaced for an operator to judge).
offline_count="$(printf '%s\n' "$RES_OUT" | grep -c 'OFFLINE' || true)"
[ -z "$offline_count" ] && offline_count=0
online_count="$(printf '%s\n' "$RES_OUT" | grep -c 'ONLINE' || true)"
[ -z "$online_count" ] && online_count=0

crs_up=0; [ "$crs_local_rc" -eq 0 ] && crs_up=1
emit_metric "$SKILL" "$TASK" "$TIER" false crs_local_up "$crs_up"
emit_metric "$SKILL" "$TASK" "$TIER" false crs_resources_online "$online_count"
emit_metric "$SKILL" "$TASK" "$TIER" false crs_resources_offline "$offline_count"

# ---- per-instance detail (optional) --------------------------------------
inst_not_running=0
if [ -n "$DB_UNIQUE_NAME" ] && command -v srvctl >/dev/null 2>&1; then
  set +e
  DB_OUT="$(srvctl status database -d "$DB_UNIQUE_NAME" 2>&1)"
  set -e
  printf '%s\n' "$DB_OUT"
  inst_not_running="$(printf '%s\n' "$DB_OUT" | grep -c 'is not running' || true)"
  [ -z "$inst_not_running" ] && inst_not_running=0
  emit_metric "$SKILL" "$TASK" "$TIER" false db_instances_not_running "$inst_not_running"

  # SCAN + ASM status are useful adjuncts.
  set +e
  printf '%s\n' "$(srvctl status scan 2>&1)"
  printf '%s\n' "$(srvctl status asm 2>&1)"
  set -e
fi

findings=0
if [ "$crs_up" -ne 1 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=crs_down -- "local CRS stack not healthy (crsctl check crs failed); see references/runbooks.md#rac-node-recovery"
  findings=$((findings + 1))
fi
if [ "$offline_count" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=crs_resources_offline count="$offline_count" -- "clusterware resource(s) OFFLINE (node/VIP/SCAN/ASM/instance); review and see runbooks.md#rac-node-recovery"
  findings=$((findings + 1))
fi
if [ "$inst_not_running" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=db_instances_not_running count="$inst_not_running" db="$DB_UNIQUE_NAME" -- "RAC database instance(s) not running; see runbooks.md#rac-node-recovery"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "RAC node/clusterware report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "RAC node/clusterware report complete; cluster healthy"
fi

exit "$EX_OK"
