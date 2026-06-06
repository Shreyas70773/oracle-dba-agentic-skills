#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only datafile / tablespace offline status monitor (self-executes freely)
#
# Datafile / tablespace offline status monitoring (L1). Runs sql/datafile_tablespace_status.sql
# through the SQLcl saved connection dba_ai_conn (wallet-backed) via the shared connect_db
# helper. Read-only: never alters a datafile/tablespace state. Surfaces findings + metrics.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   check_datafile_status.sh [--help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.
# A non-ONLINE file / tablespace is reported and logged but does NOT fail the
# script — monitoring surfaces, it does not crash. Drive alerting off the KEYVAL metrics.

set -euo pipefail

SKILL="monitoring"
TASK="datafile-status-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/datafile_tablespace_status.sql"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--help]
  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
  Reports datafiles/tempfiles/tablespaces not ONLINE and files needing recovery.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only datafile/tablespace status report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting datafile/tablespace status (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "datafile/tablespace status query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
ts_off="$(_kv tablespaces_offline)"
df_off="$(_kv datafiles_not_online)"
tf_off="$(_kv tempfiles_not_online)"
need_rec="$(_kv files_need_recovery)"

_num() { case "${1:-}" in ''|NULL|NA) return 1 ;; *[!0-9]*) return 1 ;; *) return 0 ;; esac; }
[ -n "${ts_off:-}" ]  && _num "$ts_off"  && emit_metric "$SKILL" "$TASK" "$TIER" false tablespaces_offline   "$ts_off"
[ -n "${df_off:-}" ]  && _num "$df_off"  && emit_metric "$SKILL" "$TASK" "$TIER" false datafiles_not_online  "$df_off"
[ -n "${tf_off:-}" ]  && _num "$tf_off"  && emit_metric "$SKILL" "$TASK" "$TIER" false tempfiles_not_online  "$tf_off"
[ -n "${need_rec:-}" ] && _num "$need_rec" && emit_metric "$SKILL" "$TASK" "$TIER" false files_need_recovery "$need_rec"

findings=0
_flag() { # name value
  if _num "$2" && [ "$2" -gt 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding="$1" count="$2" -- "$1 detected"
    findings=$((findings + 1))
  fi
}
_flag tablespaces_offline  "${ts_off:-0}"
_flag datafiles_not_online "${df_off:-0}"
_flag tempfiles_not_online "${tf_off:-0}"
_flag files_need_recovery  "${need_rec:-0}"

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "datafile/tablespace status WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "datafile/tablespace status complete; all ONLINE"
fi

exit "$EX_OK"
