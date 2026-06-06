#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only TEMP + UNDO tablespace usage check (self-executes freely)
#
# L1 monitoring: "Temp tablespace usage monitoring" + "Undo tablespace usage
# monitoring". Runs sql/temp_undo_usage.sql via the SQLcl saved connection
# dba_ai_conn (wallet-backed), emits metrics, and raises (non-fatal) findings for
# high TEMP/UNDO usage and recent ORA-01555 / out-of-space events.
# Read-only: no DML/DDL. Mechanism: sqlcl-mcp.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Findings surfaced + logged, NOT fatal.
#
# Usage:
#   check_temp_undo_usage.sh [--temp-warn-pct N] [--undo-warn-pct N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="monitoring"
TASK="temp-undo-usage-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/temp_undo_usage.sql"

TEMP_WARN_PCT=85
UNDO_WARN_PCT=85

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--temp-warn-pct N] [--undo-warn-pct N]
  --temp-warn-pct N   Warn when TEMP usage exceeds N% (default $TEMP_WARN_PCT).
  --undo-warn-pct N   Warn when UNDO in-use exceeds N% (default $UNDO_WARN_PCT).
  --help              Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --temp-warn-pct) TEMP_WARN_PCT="${2:?value required}"; shift 2 ;;
    --undo-warn-pct) UNDO_WARN_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only TEMP+UNDO usage report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok temp_warn="$TEMP_WARN_PCT" undo_warn="$UNDO_WARN_PCT" -- "collecting TEMP/UNDO usage (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "TEMP/UNDO usage query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

temp_pct="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL temp_max_pct_used=\([^ ]*\).*/\1/p' | tail -1)"
undo_pct="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL undo_max_pct_inuse=\([^ ]*\).*/\1/p' | tail -1)"
ora1555="$(printf '%s\n' "$REPORT"    | sed -n 's/.*KEYVAL undo_ora01555_24h=\([^ ]*\).*/\1/p' | tail -1)"
nospace="$(printf '%s\n' "$REPORT"    | sed -n 's/.*KEYVAL undo_nospace_24h=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${temp_pct:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false temp_max_pct_used "$temp_pct"
[ -n "${undo_pct:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false undo_max_pct_inuse "$undo_pct"
[ -n "${ora1555:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false undo_ora01555_24h "$ora1555"
[ -n "${nospace:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false undo_nospace_24h "$nospace"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$temp_pct" && awk "BEGIN{exit !($temp_pct >= $TEMP_WARN_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=temp_high pct_used="$temp_pct" threshold="$TEMP_WARN_PCT" -- "TEMP usage over warn threshold"
  findings=$((findings + 1))
fi
if _num "$undo_pct" && awk "BEGIN{exit !($undo_pct >= $UNDO_WARN_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=undo_high pct_inuse="$undo_pct" threshold="$UNDO_WARN_PCT" -- "UNDO active+unexpired over warn threshold"
  findings=$((findings + 1))
fi
if _num "$ora1555" && [ "${ora1555%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=ora01555 count="$ora1555" -- "ORA-01555 snapshot-too-old in last 24h (consider undo_retention)"
  findings=$((findings + 1))
fi
if _num "$nospace" && [ "${nospace%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=undo_nospace count="$nospace" -- "UNDO out-of-space (ORA-30036) in last 24h"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "TEMP/UNDO report complete WITH findings"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "TEMP/UNDO report complete; no threshold findings"
fi

exit "$EX_OK"
