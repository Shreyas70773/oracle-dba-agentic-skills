#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only standard DBA health check report
#
# health_check.sh - Run the standard routine-maintenance health check for Oracle 19c
# & 23ai (EE; single_instance / Data Guard). Read-only: it runs sql/health_check.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via connect_db and surfaces
# instance/DB status, tablespace pressure, invalid objects, recyclebin space,
# outstanding alerts and Data Guard apply/transport lag. Safe on a standby (read-only).
#
# In-DB only: no host mutation. No SYSDBA, no plaintext credentials. Sources lib.sh.
#
# Usage:
#   health_check.sh [--help]
#
# Exit codes: 0 ok, 4 connect (dba_ai_conn/SQLcl unreachable). (see _common conventions)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="health-check"
TIER="T1"

case "${1:-}" in
  -h|--help)
    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
    exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument '$1'" >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "OBSERVE" "read-only standard health-check report (no changes)"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl binary '$ODB_SQLCL_BIN' not found"
  exit "$EX_CONNECT"
fi

# Read-only report routed through connect_db (sanctioned, redacting, secret-guarded).
if ! connect_db "$SKILL" "$TASK" "@$SQL_DIR/health_check.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "health check could not run over dba_ai_conn"
  exit "$EX_CONNECT"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "health-check report produced"
exit "$EX_OK"
