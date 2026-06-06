#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only RMAN backup job + status report (self-executes freely)
#
# Backup job monitoring & verification (L1). Queries V$RMAN_BACKUP_JOB_DETAILS,
# V$RMAN_STATUS, V$BACKUP_DATAFILE/REDOLOG and the FRA via the SQLcl saved
# connection dba_ai_conn (wallet-backed). Read-only: no RMAN mutation, no DML.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_backup_status.sh [--max-db-age-hours N] [--max-arch-age-hours N] [--help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.
# A "stale backup" or "failed job" finding is reported (and logged) but does NOT
# fail the script — monitoring should surface, not crash. Use the KEYVAL metrics
# in the output / log to drive alerting thresholds downstream.

set -euo pipefail

SKILL="backup"
TASK="backup-status-l1"
TIER="T1"

# Source shared helpers (connect_db, log_event, precheck, emit_metric, print_banner).
# This script lives in scripts/checks/, so _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/backup_status.sql"

MAX_DB_AGE_HOURS=26     # default: nightly L0/L1 expected within ~26h
MAX_ARCH_AGE_HOURS=4    # default: archivelog backups expected within ~4h

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-db-age-hours N] [--max-arch-age-hours N]
  --max-db-age-hours N    Warn if newest datafile backup older than N hours (default $MAX_DB_AGE_HOURS).
  --max-arch-age-hours N  Warn if newest archivelog backup older than N hours (default $MAX_ARCH_AGE_HOURS).
  --help                  Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-db-age-hours)   MAX_DB_AGE_HOURS="${2:?value required}"; shift 2 ;;
    --max-arch-age-hours) MAX_ARCH_AGE_HOURS="${2:?value required}"; shift 2 ;;
    --help|-h)            usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only backup status report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable + OPEN via the saved connection (read-only probe).
# connect_db is a sourced function; precheck runs it in-process (no subshell), so we
# pass it directly rather than via 'bash -c' (which would not see sourced functions).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting RMAN backup status (read-only)"

# Run the report. connect_db echoes (redacted) SQLcl output to stdout for the operator.
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "backup status query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Parse KEYVAL lines the SQL emitted and turn them into metrics + threshold findings.
db_age="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL last_db_backup_age_hours=\([^ ]*\).*/\1/p'   | tail -1)"
arch_age="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL last_arch_backup_age_hours=\([^ ]*\).*/\1/p' | tail -1)"
failed_jobs="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL failed_jobs_7d=\([^ ]*\).*/\1/p' | tail -1)"
fra_pct="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL fra_pct_used=\([^ ]*\).*/\1/p'  | tail -1)"

[ -n "${db_age:-}" ]      && emit_metric "$SKILL" "$TASK" "$TIER" false last_db_backup_age_hours "$db_age"
[ -n "${arch_age:-}" ]    && emit_metric "$SKILL" "$TASK" "$TIER" false last_arch_backup_age_hours "$arch_age"
[ -n "${failed_jobs:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false failed_jobs_7d "$failed_jobs"
[ -n "${fra_pct:-}" ]     && emit_metric "$SKILL" "$TASK" "$TIER" false fra_pct_used "$fra_pct"

# Threshold findings — reported, not fatal (T1 surfaces; it does not act).
findings=0
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

if _num "$db_age" && awk "BEGIN{exit !($db_age > $MAX_DB_AGE_HOURS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=stale_db_backup age_hours="$db_age" threshold="$MAX_DB_AGE_HOURS" -- "newest datafile backup exceeds threshold"
  findings=$((findings + 1))
fi
if _num "$arch_age" && awk "BEGIN{exit !($arch_age > $MAX_ARCH_AGE_HOURS)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=stale_arch_backup age_hours="$arch_age" threshold="$MAX_ARCH_AGE_HOURS" -- "newest archivelog backup exceeds threshold"
  findings=$((findings + 1))
fi
if _num "$failed_jobs" && [ "${failed_jobs%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=failed_jobs count="$failed_jobs" -- "RMAN jobs not COMPLETED in last 7d"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "backup status report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "backup status report complete; no threshold findings"
fi

exit "$EX_OK"
