#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only sensitive-data discovery (self-executes freely)
#
# Sensitive data discovery — ASSESSMENT (L2). Runs sql/sensitive_data_discovery.sql
# through the SQLcl saved connection dba_ai_conn (wallet-backed). Reads ONLY the data
# dictionary (column names) + existing redaction/TSDP policy metadata — it does NOT
# read table DATA, so it cannot leak PII. Flags candidate sensitive COLUMNS and
# already-protected columns. Read-only.
#
# Runs on Oracle 19c and 23ai EE. Idempotent (read-only). Deep content scanning is
# operator-driven (Oracle Data Safe / DBMS_TSDP_MANAGE) — see runbook #tsdp.
#
# Usage:  sensitive_data_discovery.sh [--help]
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="security"
TASK="sensitive-discovery-l2"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/sensitive_data_discovery.sql"

case "${1:-}" in
  --help|-h)
    cat >&2 <<EOF
Usage: $(basename "$0")
Read-only (T1) metadata-only sensitive-data discovery. Uses SQLcl saved connection
dba_ai_conn; reads dictionary column names only (no table DATA), no credentials on argv.
EOF
    exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument: $1" >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" OBSERVE "read-only sensitive-data discovery (dictionary metadata only; reads no PII)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "discovering candidate sensitive columns (metadata only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "sensitive-data discovery query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
candidates="$(_kv candidate_sensitive_columns)"
protected="$(_kv redaction_protected_columns)"

[ -n "${candidates:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false candidate_sensitive_columns "$candidates"
[ -n "${protected:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false redaction_protected_columns "$protected"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

if _num "$candidates" && [ "${candidates%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=unprotected_sensitive_candidates count="$candidates" protected="${protected:-0}" -- "candidate sensitive columns found — consider Data Redaction / TDE (see runbooks)"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok candidates="${candidates:-0}" protected="${protected:-0}" -- "sensitive-data discovery complete"
exit "$EX_OK"
