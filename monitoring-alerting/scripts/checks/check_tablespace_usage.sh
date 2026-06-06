#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only permanent tablespace space-usage check (self-executes freely)
#
# L1 monitoring: "Tablespace space usage monitoring". Runs sql/tablespace_usage.sql
# via the SQLcl saved connection dba_ai_conn (wallet-backed), emits per-DB metrics,
# and raises (non-fatal) findings when usage crosses warn/critical thresholds.
# Read-only: no DML/DDL. Mechanism: sqlcl-mcp.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Findings are surfaced + logged, NOT fatal —
# monitoring reports; remediation (add datafile / resize) is a separate action.
#
# Usage:
#   check_tablespace_usage.sh [--warn-pct N] [--crit-pct N] [--help]
#
# Exit codes: 0 ok (even with findings), 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="monitoring"
TASK="tablespace-usage-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/tablespace_usage.sql"

WARN_PCT=85
CRIT_PCT=95

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--warn-pct N] [--crit-pct N]
  --warn-pct N   Warn finding when a tablespace exceeds N% (default $WARN_PCT).
  --crit-pct N   Critical finding when a tablespace exceeds N% (default $CRIT_PCT).
  --help         Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --warn-pct) WARN_PCT="${2:?value required}"; shift 2 ;;
    --crit-pct) CRIT_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only tablespace usage report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok warn_pct="$WARN_PCT" crit_pct="$CRIT_PCT" -- "collecting tablespace usage (read-only)"

# Pass thresholds as positional binds (&1=warn, &2=crit) consumed by the SQL.
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE" "$WARN_PCT" "$CRIT_PCT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "tablespace usage query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

max_pct="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL ts_max_pct_used=\([^ ]*\).*/\1/p' | tail -1)"
max_name="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL ts_max_used_name=\([^ ]*\).*/\1/p' | tail -1)"
over_crit="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL ts_over_crit_count=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${max_pct:-}" ]   && emit_metric "$SKILL" "$TASK" "$TIER" false tablespace_max_pct_used "$max_pct"
[ -n "${over_crit:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false tablespace_over_crit_count "$over_crit"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$max_pct" && awk "BEGIN{exit !($max_pct >= $CRIT_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=tablespace_critical tablespace="${max_name:-?}" pct_used="$max_pct" threshold="$CRIT_PCT" -- "tablespace at/over CRITICAL"
  findings=$((findings + 1))
elif _num "$max_pct" && awk "BEGIN{exit !($max_pct >= $WARN_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=tablespace_warn tablespace="${max_name:-?}" pct_used="$max_pct" threshold="$WARN_PCT" -- "tablespace at/over WARN"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "tablespace usage report complete WITH findings"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "tablespace usage report complete; no threshold findings"
fi

exit "$EX_OK"
