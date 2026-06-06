#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only backup success/failure monitor (self-executes freely)
#
# Backup success/failure monitoring (L1, monitoring domain roll-up). Runs
# sql/backup_health.sql through the SQLcl saved connection dba_ai_conn (wallet-backed).
# Read-only: never mutates RMAN config or runs a backup. Surfaces freshness + failures
# for alerting/ticketing. (Deep RMAN job analysis lives in the backup-and-recovery skill.)
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent (read-only).
#
# Usage:
#   check_backup_health.sh [--max-db-age-hours N] [--max-arch-age-hours N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect. Findings reported, never fatal.

set -euo pipefail

SKILL="monitoring"
TASK="backup-health-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/backup_health.sql"

MAX_DB_AGE_HOURS=26
MAX_ARCH_AGE_HOURS=4

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-db-age-hours N] [--max-arch-age-hours N] [--help]
  --max-db-age-hours N    Flag if newest datafile backup older than N hours (default $MAX_DB_AGE_HOURS).
  --max-arch-age-hours N  Flag if newest archivelog backup older than N hours (default $MAX_ARCH_AGE_HOURS).
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-db-age-hours)   MAX_DB_AGE_HOURS="${2:?value required}"; shift 2 ;;
    --max-arch-age-hours) MAX_ARCH_AGE_HOURS="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MAX_DB_AGE_HOURS"   in ''|*[!0-9]*) echo "ERROR: --max-db-age-hours must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$MAX_ARCH_AGE_HOURS" in ''|*[!0-9]*) echo "ERROR: --max-arch-age-hours must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only backup success/failure report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting backup health roll-up (read-only)"

SQL_INPUT="DEFINE MAX_DB_AGE_HOURS=$MAX_DB_AGE_HOURS
DEFINE MAX_ARCH_AGE_HOURS=$MAX_ARCH_AGE_HOURS
@$SQL_FILE"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "$SQL_INPUT")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "backup health query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
db_age="$(_kv last_db_backup_age_hours)"
arch_age="$(_kv last_arch_backup_age_hours)"
failed24="$(_kv backup_jobs_failed_24h)"
failed7d="$(_kv backup_jobs_failed_7d)"
db_stale="$(_kv db_backup_stale)"
arch_stale="$(_kv arch_backup_stale)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${db_age:-}" ]   && _num "$db_age"   && emit_metric "$SKILL" "$TASK" "$TIER" false last_db_backup_age_hours "$db_age"
[ -n "${arch_age:-}" ] && _num "$arch_age" && emit_metric "$SKILL" "$TASK" "$TIER" false last_arch_backup_age_hours "$arch_age"
[ -n "${failed24:-}" ] && _num "$failed24" && emit_metric "$SKILL" "$TASK" "$TIER" false backup_jobs_failed_24h "$failed24"
[ -n "${failed7d:-}" ] && _num "$failed7d" && emit_metric "$SKILL" "$TASK" "$TIER" false backup_jobs_failed_7d "$failed7d"

findings=0
if [ "${db_stale:-0}" = "1" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=stale_db_backup age_hours="${db_age:-NA}" threshold="$MAX_DB_AGE_HOURS" -- "newest datafile backup exceeds threshold"
  findings=$((findings + 1))
fi
if [ "${arch_stale:-0}" = "1" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=stale_arch_backup age_hours="${arch_age:-NA}" threshold="$MAX_ARCH_AGE_HOURS" -- "newest archivelog backup exceeds threshold"
  findings=$((findings + 1))
fi
if _num "$failed24" && [ "${failed24%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=failed_backup_jobs count="$failed24" window=24h -- "RMAN jobs not COMPLETED in last 24h"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "backup health report WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "backup health report complete; backups fresh and succeeding"
fi

exit "$EX_OK"
