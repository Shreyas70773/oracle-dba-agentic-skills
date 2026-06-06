#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Oracle Sharding topology / chunk distribution report (self-executes freely)
#
# Oracle Sharding inspection (L3 family). Read-only report of the shard topology and
# chunk distribution, run on the SHARD CATALOG database via the SQLcl saved connection
# dba_ai_conn (wallet-backed). No DDL/DML.
#
# Sharding SETUP & MANAGEMENT (GDSCTL: CREATE SHARDCATALOG / ADD SHARD / DEPLOY,
# shard director (GSM) provisioning via srvctl, chunk MOVE/SPLIT, region/replication
# topology) is host-level, cannot go through SQLcl MCP, and is structural/HA-impacting
# -> TIER 3 runbook references/runbooks.md#sharding (never self-executes).
#
# Gracefully degrades on a non-sharded DB (the sharding views are absent): the SQL uses
# WHENEVER SQLERROR CONTINUE and prints a KEYVAL note. The wrapper stays exit 0.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition.
#
# Usage:
#   check_sharding.sh [--help]
#
# Exit codes (see _common conventions): 0 ok, 4 connect.

set -euo pipefail

SKILL="advanced-features"
TASK="sharding-report-l1"
TIER="T1"

# This script lives in scripts/checks/, so _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/sharding_topology_report.sql"

case "${1:-}" in
  --help|-h)
    cat >&2 <<EOF
Usage: $(basename "$0")
Read-only (T1) Oracle Sharding topology report. Run on the shard catalog DB via
dba_ai_conn. Sharding SETUP/MANAGEMENT is TIER 3: references/runbooks.md#sharding.
EOF
    exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument: $1" >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" OBSERVE "read-only sharding topology report (setup/mgmt is TIER 3)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "sharding topology query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

views="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL gsmcatalog_views=\([^ ]*\).*/\1/p' | tail -1)"
[ -n "${views:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false gsmcatalog_views "$views"
if [ "${views:-0}" = "0" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=not_a_shard_catalog -- "no sharding catalog views: this DB is not a shard catalog (manage sharding via runbook #sharding)"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "sharding topology report complete"
exit "$EX_OK"
