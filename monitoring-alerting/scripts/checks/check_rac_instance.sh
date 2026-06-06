#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only RAC instance / interconnect monitor (in-DB; self-executes freely)
#
# RAC instance monitoring (L1, in-DB half). Runs sql/rac_instance_status.sql through the
# SQLcl saved connection dba_ai_conn (wallet-backed). Read-only over GV$INSTANCE /
# GV$CLUSTER_INTERCONNECTS / GV$SYSTEM_EVENT: active instances, interconnect, gc-block loss.
#
# This sees only the in-DB layer. The NODE / clusterware layer (crsctl/srvctl: VIP, SCAN,
# ASM, node up/down) is covered by the host-level companion rac_monitor.sh/.ps1.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition. RAC (harmless on single_instance).
# Idempotent (read-only).
#
# Usage:
#   check_rac_instance.sh [--expected-instances N] [--help]
#     --expected-instances N  Flag when fewer than N instances are OPEN (default 0 = auto).
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="rac-instance-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/rac_instance_status.sql"

EXPECTED_INSTANCES=0

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--expected-instances N] [--help]
  --expected-instances N  Flag when fewer than N instances are OPEN (default $EXPECTED_INSTANCES = auto/no minimum).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
  For node/clusterware status (crsctl/srvctl) use the host companion rac_monitor.sh/.ps1.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --expected-instances) EXPECTED_INSTANCES="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$EXPECTED_INSTANCES" in ''|*[!0-9]*) echo "ERROR: --expected-instances must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only RAC instance (in-DB) report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok expected_instances="$EXPECTED_INSTANCES" -- "collecting RAC instance status (read-only, in-DB)"

SQL_INPUT="DEFINE EXPECTED_INSTANCES=$EXPECTED_INSTANCES
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "RAC instance query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
is_rac="$(_kv is_rac)"
active="$(_kv active_instances)"
not_open="$(_kv instances_not_open)"
gc_lost="$(_kv gc_blocks_lost)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${active:-}" ]   && _num "$active"   && emit_metric "$SKILL" "$TASK" "$TIER" false active_instances "$active"
[ -n "${not_open:-}" ] && _num "$not_open" && emit_metric "$SKILL" "$TASK" "$TIER" false instances_not_open "$not_open"
[ -n "${gc_lost:-}" ]  && _num "$gc_lost"  && emit_metric "$SKILL" "$TASK" "$TIER" false gc_blocks_lost "$gc_lost"

findings=0
if _num "$not_open" && [ "$not_open" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=instances_not_open count="$not_open" -- "RAC instance(s) not OPEN; check node/clusterware via rac_monitor.sh and runbooks.md#rac-node-recovery"
  findings=$((findings + 1))
fi
if [ "$EXPECTED_INSTANCES" -gt 0 ] && _num "$active" && [ "$active" -lt "$EXPECTED_INSTANCES" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=instances_below_expected active="$active" expected="$EXPECTED_INSTANCES" -- "fewer OPEN instances than expected; see runbooks.md#rac-node-recovery"
  findings=$((findings + 1))
fi
if _num "$gc_lost" && [ "$gc_lost" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=gc_blocks_lost count="$gc_lost" -- "global cache blocks lost; interconnect health degraded"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok is_rac="${is_rac:-NA}" findings="$findings" -- "RAC instance report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok is_rac="${is_rac:-NA}" findings=0 -- "RAC instance report complete; all instances healthy"
fi

exit "$EX_OK"
