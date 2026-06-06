#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only ORA-error diagnosis (self-executes freely)
#
# ORA-error diagnosis (L2). Surfaces every occurrence of a given ORA-NNNNN code in
# the alert log / ADR (V$DIAG_ALERT_EXT, V$DIAG_INCIDENT) through the SQLcl saved
# connection dba_ai_conn (wallet), then looks the code up in the local Known Error
# DB (KEDB) and prints the recommended first action. Read-only: no DML/DDL, no kill,
# no host action. An ORA-00600/07445 (internal error) finding is flagged and routed
# to the deep runbook references/runbooks.md#ora-600-7445 — this script never opens
# or works the SR itself.
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent by
# nature (read-only). Safe to schedule.
#
# Usage:
#   ora_error_diagnose.sh --code 01555 [--kedb /path/to/kedb.md]
#   ora_error_diagnose.sh --code 00600           # internal-error: flags + runbook pointer
#   ora_error_diagnose.sh                         # broad internal/critical-error scan
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 3 precheck, 4 connect.
# A finding (error present / internal error) is REPORTED, not fatal — T1 surfaces.

set -euo pipefail

SKILL="incident"
TASK="ora-error-diagnose-l2"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
REF_DIR="$SCRIPT_DIR/../references"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_FILE="$SQL_DIR/ora_error_diagnose.sql"
KEDB_FILE="${ODB_KEDB_FILE:-$REF_DIR/kedb.md}"
RUNBOOK_600="references/runbooks.md#ora-600-7445"

CODE="ALL"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--code <NNNNN>] [--kedb <file>]
  --code <NNNNN>  Numeric ORA code WITHOUT the ORA- prefix (e.g. 01555, 00600, 4031).
                  Omit / 'ALL' for a broad internal/critical-error scan.
  --kedb <file>   Known Error DB markdown file (default $KEDB_FILE).
  --help          Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --code) CODE="${2:?value required}"; shift 2 ;;
    --kedb) KEDB_FILE="${2:?value required}"; shift 2 ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate the code: digits only (KEDB lookup + SQL substitution safety), or ALL.
if [ "$CODE" != "ALL" ] && ! printf '%s' "$CODE" | grep -Eq '^[0-9]{3,5}$'; then
  echo "ERROR: --code '$CODE' must be 3-5 digits (no ORA- prefix) or omitted." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid ORA code"
  exit "$EX_USAGE"
fi

print_banner "$TIER" OBSERVE "read-only ORA-error diagnosis + KEDB lookup"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: dba_ai_conn reachable (read-only probe). connect_db is a sourced function.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" -- "diagnosing ORA-$CODE (read-only)"

# Pass the ORA code into the SQL via a DEFINE prepended to the @script call.
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE ORA_CODE=$CODE
@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" ora_code="$CODE" -- "ORA-error diagnosis query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

OCCUR="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL occurrences_30d=\([^ ]*\).*/\1/p' | tail -1)"
INTERNAL="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL is_internal_error=\([^ ]*\).*/\1/p' | tail -1)"
LAST_SEEN="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL last_seen=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${OCCUR:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false ora_occurrences_30d "$OCCUR"

# --- KEDB lookup (Known Error DB documentation task L2) ---
echo "----- KEDB lookup for ORA-$CODE -----" >&2
if [ "$CODE" != "ALL" ] && [ -f "$KEDB_FILE" ]; then
  # KEDB rows are markdown anchors of the form '<a id="ora-<code>">' or a table row
  # 'ORA-<code>'. Print the matching block (anchor through the next anchor).
  if grep -Eq "ora-0*${CODE}\b|ORA-0*${CODE}\b" "$KEDB_FILE"; then
    awk -v c="$CODE" '
      BEGIN { inblk=0 }
      $0 ~ ("ora-0*" c "\"") { inblk=1 }
      inblk && /^<a id=/ && $0 !~ ("ora-0*" c "\"") { inblk=0 }
      inblk { print }
    ' "$KEDB_FILE" >&2 || true
    log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" finding=kedb_hit -- "KEDB entry found for ORA-$CODE"
  else
    echo "(no KEDB entry for ORA-$CODE yet — add one with scripts/kedb_document.sh)" >&2
    log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" finding=kedb_miss -- "no KEDB entry for ORA-$CODE"
  fi
fi

# --- Internal-error routing (ORA-00600 / ORA-07445) ---
if [ "${INTERNAL:-false}" = "true" ] || printf '%s' "$CODE" | grep -Eq '^0*(600|7445)$'; then
  cat >&2 <<EOF
================================================================================
  INTERNAL ERROR (ORA-00600 / ORA-07445) DIAGNOSIS PATH
  This is a deep RCA / Oracle-Support task (L3). Do NOT attempt a fix from this
  report. Collect diagnostics (scripts/collect_diagnostics.sh) and follow:
      $RUNBOOK_600
  last_seen=${LAST_SEEN:-unknown} occurrences_30d=${OCCUR:-0}
================================================================================
EOF
  log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" finding=internal_error last_seen="${LAST_SEEN:-unknown}" -- "internal error; route to runbook $RUNBOOK_600"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" occurrences_30d="${OCCUR:-0}" -- "ORA-error diagnosis complete"
exit "$EX_OK"
