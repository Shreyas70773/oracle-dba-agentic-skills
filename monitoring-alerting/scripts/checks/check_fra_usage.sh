#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Fast Recovery Area (FRA) usage check (self-executes freely)
#
# L1 monitoring: "FRA (Fast Recovery Area) usage monitoring". Runs sql/fra_usage.sql
# via the SQLcl saved connection dba_ai_conn (wallet-backed), emits metrics, and
# raises (non-fatal) findings when FRA effective usage crosses thresholds.
# Read-only: no DML/DDL. Mechanism: sqlcl-mcp.
#
# A full FRA STALLS the database (ORA-19809/19815) — this is among the highest-value
# space alerts. We alert on EFFECTIVE usage (used - reclaimable), which is the real
# pressure once Oracle has reclaimed obsolete files.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
#
# Usage:
#   check_fra_usage.sh [--warn-pct N] [--crit-pct N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="monitoring"
TASK="fra-usage-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/fra_usage.sql"

WARN_PCT=80
CRIT_PCT=90

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--warn-pct N] [--crit-pct N]
  --warn-pct N   Warn when FRA effective usage exceeds N% (default $WARN_PCT).
  --crit-pct N   Critical when FRA effective usage exceeds N% (default $CRIT_PCT).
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

print_banner "$TIER" OBSERVE "read-only FRA usage report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok warn_pct="$WARN_PCT" crit_pct="$CRIT_PCT" -- "collecting FRA usage (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "FRA usage query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

configured="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL fra_configured=\([^ ]*\).*/\1/p' | tail -1)"
pct_used="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL fra_pct_used=\([^ ]*\).*/\1/p' | tail -1)"
pct_eff="$(printf '%s\n' "$REPORT"    | sed -n 's/.*KEYVAL fra_pct_effective=\([^ ]*\).*/\1/p' | tail -1)"

if [ "${configured:-0}" != "1" ]; then
  emit_metric "$SKILL" "$TASK" "$TIER" false fra_configured 0
  log_event "$SKILL" "$TASK" "$TIER" false ok note=fra_not_configured -- "no FRA configured (db_recovery_file_dest_size=0); not a failure"
  exit "$EX_OK"
fi

[ -n "${pct_used:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false fra_pct_used "$pct_used"
[ -n "${pct_eff:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false fra_pct_effective "$pct_eff"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$pct_eff" && awk "BEGIN{exit !($pct_eff >= $CRIT_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=fra_critical pct_effective="$pct_eff" threshold="$CRIT_PCT" -- "FRA effective usage at/over CRITICAL (risk of DB stall)"
  findings=$((findings + 1))
elif _num "$pct_eff" && awk "BEGIN{exit !($pct_eff >= $WARN_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=fra_warn pct_effective="$pct_eff" threshold="$WARN_PCT" -- "FRA effective usage at/over WARN"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "FRA usage report complete WITH findings"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "FRA usage report complete; no threshold findings"
fi

exit "$EX_OK"
