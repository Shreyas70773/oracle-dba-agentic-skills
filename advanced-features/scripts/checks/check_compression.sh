#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only table/partition compression inventory + candidate advisor (self-executes freely)
#
# Compression inventory & advisor (L1/L2 observe). Reports table/partition compression
# state and the largest uncompressed candidates via the SQLcl saved connection
# dba_ai_conn (wallet-backed). Read-only: no DDL, no DML. Backs the "Basic/OLTP
# compression implementation" decision and the HCC eligibility decision.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_compression.sh [--owner SCHEMA] [--help]
#     --owner SCHEMA   Restrict to one schema (SQL LIKE pattern); default '%' (all app schemas).
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.
# A finding (many large uncompressed segments) is reported via KEYVAL metrics, never fatal.

set -euo pipefail

SKILL="advanced-features"
TASK="compression-inventory-l1"
TIER="T1"

# This script lives in scripts/checks/, so _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/compression_report.sql"

OWNER_FILTER="%"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--owner SCHEMA]
  --owner SCHEMA   Restrict to one schema (SQL LIKE pattern); default '%' (all app schemas).
  --help           Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner) OWNER_FILTER="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Guard against an owner value that smells like a credential or contains a quote.
if printf '%s' "$OWNER_FILTER" | grep -q "'"; then
  echo "ERROR: --owner must not contain a single quote." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid owner filter"
  exit "$EX_USAGE"
fi

print_banner "$TIER" OBSERVE "read-only compression inventory + candidate advisor"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
# connect_db is a sourced function; precheck runs it in-process (no subshell).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER_FILTER" -- "collecting compression inventory (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE OWNER_FILTER=$OWNER_FILTER
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "compression report query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Turn the KEYVAL summary the SQL emitted into metrics.
comp="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL compressed_tables=\([^ ]*\).*/\1/p'   | tail -1)"
uncomp="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL uncompressed_tables=\([^ ]*\).*/\1/p' | tail -1)"
[ -n "${comp:-}" ]   && emit_metric "$SKILL" "$TASK" "$TIER" false compressed_tables "$comp"
[ -n "${uncomp:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false uncompressed_tables "$uncomp"

log_event "$SKILL" "$TASK" "$TIER" false ok -- "compression inventory report complete"
exit "$EX_OK"
