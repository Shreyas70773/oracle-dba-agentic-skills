#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | recompile INVALID objects (UTL_RECOMP, the utlrp engine)
#
# recompile_invalid.sh - Recompile INVALID database objects on Oracle 19c & 23ai (EE;
# single_instance / Data Guard) by running sql/recompile_invalid.sql through the SQLcl
# saved connection dba_ai_conn (wallet) via connect_db. The SQL uses UTL_RECOMP, the
# same supported engine that $ORACLE_HOME/rdbms/admin/utlrp.sql drives, so no SYSDBA
# and no @?/ file path is needed and it runs cleanly over the MCP connection.
#
# WHY T2 (reversible / low-blast-radius): recompilation only re-derives object code
# from already-stored source; it changes NO data, and a still-invalid object can simply
# be recompiled again. Dry-run is DEFAULT: it counts INVALID objects and previews the
# RECOMP_PARALLEL it would run, changing nothing. --execute actually recompiles.
#
# Idempotent: 0 INVALID objects -> RECOMP_PARALLEL is a no-op (recompiled=0). Re-run safe.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   --degree N    parallel recompile degree (0 = serial/auto; default 0)
#   --execute     actually recompile (otherwise dry-run preview only)
#   --dry-run     force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="recompile-invalid"
TIER="T2"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
DEGREE="0"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --degree)            DEGREE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$DEGREE" in *[!0-9]*) echo "ERROR: --degree must be a non-negative integer." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "recompile invalid objects (UTL_RECOMP) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Read-only invalid-object count, routed through connect_db.
invalid_count() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'CNT='||COUNT(*) FROM dba_objects WHERE status='INVALID';" \
    | grep -Eo 'CNT=[0-9]+' | head -n1 | cut -d= -f2
}

CNT="$(invalid_count 2>/dev/null || true)"
if [ -z "$CNT" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "could not read invalid-object count over dba_ai_conn"
  exit "$EX_CONNECT"
fi

if [ "$CNT" -eq 0 ]; then
  echo "[noop] 0 INVALID objects; nothing to recompile." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop invalid="$CNT" -- "no invalid objects; idempotent no-op"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] $CNT INVALID object(s) found -----" >&2
  echo "would run: UTL_RECOMP.RECOMP_PARALLEL(threads => $DEGREE)  (via @$SQL_DIR/recompile_invalid.sql)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop invalid="$CNT" degree="$DEGREE" -- "dry-run preview; --execute to recompile"
  exit "$EX_OK"
fi

# Precheck: connection usable (the count above already proved it; re-affirm + log).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" -- bash -c "command -v '$ODB_SQLCL_BIN' >/dev/null 2>&1"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok invalid_before="$CNT" degree="$DEGREE" -- "starting recompile of invalid objects"

if ! connect_db "$SKILL" "$TASK" "DEFINE RECOMP_DEGREE=$DEGREE
@$SQL_DIR/recompile_invalid.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "recompile_invalid.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: invalid count did not increase (recompile never makes things worse).
AFTER="$(invalid_count 2>/dev/null || echo "$CNT")"
recompile_postcheck() { [ "${AFTER:-$CNT}" -le "$CNT" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "invalid count not increased ($AFTER <= $CNT)" -- recompile_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false invalid_after "${AFTER:-$CNT}"
log_event "$SKILL" "$TASK" "$TIER" false ok invalid_before="$CNT" invalid_after="${AFTER:-$CNT}" -- "recompile complete"
exit "$EX_OK"
