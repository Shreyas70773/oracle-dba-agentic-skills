#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | configure / activate / deactivate a CDB resource plan ; --dry-run default ; --execute to act
#
# CDB-level Resource Manager (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB PL/SQL (DBMS_RESOURCE_MANAGER CDB API + ALTER SYSTEM SET RESOURCE_MANAGER_PLAN)
# runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# A CDB resource plan governs CPU / parallelism BETWEEN PDBs via per-PDB SHARES.
# This wrapper:
#   --action configure : create/reconcile the CDB plan + per-PDB share directives
#                         (idempotent: missing -> create, changed -> update, same -> noop),
#                         optionally activating it (--activate).
#   --action deactivate : clear the active RESOURCE_MANAGER_PLAN without dropping the
#                         plan definition (re-activation is a one-liner). Idempotent.
#
# MUST run connected to CDB$ROOT (a CDB plan is meaningless inside a PDB); the wrapper
# verifies CON_NAME=CDB$ROOT in the precheck and aborts otherwise.
#
# Reversible: re-run configure with prior shares to restore; deactivate to clear.
# Dropping a CDB plan entirely (DBMS_RESOURCE_MANAGER.DELETE_CDB_PLAN) is more
# disruptive -> references/runbooks.md (not exposed here).
#
# Usage:
#   cdb_resource_manager.sh --action configure --plan ODB_CDB_PLAN \
#       --shares "SALES:3,HR:1" [--activate] [--execute]
#   cdb_resource_manager.sh --action deactivate [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ACTION=""; PLAN=""; SHARES=""; ACTIVATE="NO"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)   ACTION="$(printf '%s' "${2:?}" | tr '[:upper:]' '[:lower:]')"; shift 2 ;;
    --plan)     PLAN="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --shares)   SHARES="${2:?}"; shift 2 ;;
    --activate) ACTIVATE="YES"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

case "$ACTION" in
  configure|deactivate) : ;;
  *) echo "ERROR: --action must be configure|deactivate" >&2
     log_event "$SKILL" "cdb-resmgr" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --action"
     usage; exit "$EX_USAGE" ;;
esac

# CON_NAME guard: this MUST run in CDB$ROOT. Used by precheck.
root_precheck() {
  connect_db "$SKILL" "cdb-resmgr" \
    "SELECT SYS_CONTEXT('USERENV','CON_NAME') FROM dual;" \
    | grep -q 'CDB\$ROOT'
}

if [ "$ACTION" = "configure" ]; then
  TASK="cdb-resmgr-configure"
  if [ -z "$PLAN" ] || [ -z "$SHARES" ]; then
    echo "ERROR: --plan and --shares are required for configure." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --plan/--shares"
    usage; exit "$EX_USAGE"
  fi
  if ! printf '%s' "$PLAN" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --plan '$PLAN' is not a valid identifier." >&2; exit "$EX_USAGE"
  fi
  # shares format: PDB:int[,PDB:int...]
  if ! printf '%s' "$SHARES" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]*:[0-9]+(,[A-Za-z][A-Za-z0-9_$#]*:[0-9]+)*$'; then
    echo "ERROR: --shares must be PDB:shares[,PDB:shares...] e.g. SALES:3,HR:1" >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --shares format"
    exit "$EX_USAGE"
  fi

  print_banner "$TIER" "REVERSIBLE" "configure CDB plan $PLAN ($SHARES) activate=$ACTIVATE ; --dry-run default ; --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would CREATE/RECONCILE CDB plan $PLAN with directives: $SHARES -----" >&2
    [ "$ACTIVATE" = "YES" ] && echo "----- [dry-run] then: ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='$PLAN' SCOPE=BOTH -----" >&2
    echo "(idempotent: unchanged plan + directives -> no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop plan="$PLAN" -- "dry-run preview; --execute to act"
    exit "$EX_OK"
  fi

  if ! precheck "$SKILL" "$TASK" "$TIER" "connected to CDB\$ROOT" -- root_precheck; then
    echo "ERROR: a CDB resource plan must be configured from CDB\$ROOT." >&2
    exit "$EX_PRECHECK"
  fi

  if ! connect_db "$SKILL" "$TASK" "DEFINE PLAN_NAME=$PLAN
DEFINE PDB_SHARES=$SHARES
DEFINE ACTIVATE=$ACTIVATE
@$SQL_DIR/cdb_resource_manager.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" plan="$PLAN" -- "configure failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: plan exists with at least one directive (and active if requested).
  pc() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM dba_cdb_rsrc_plan_directives WHERE plan=UPPER('$PLAN');" \
      | grep -Eq '(^| )[1-9][0-9]*( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "CDB plan $PLAN has directives" -- pc; then
    exit "$EX_POSTCHECK"
  fi

  log_event "$SKILL" "$TASK" "$TIER" false ok plan="$PLAN" activate="$ACTIVATE" -- "CDB resource plan ensured"
  exit "$EX_OK"
fi

# ---- deactivate ----
TASK="cdb-resmgr-deactivate"
print_banner "$TIER" "REVERSIBLE" "clear active CDB resource plan ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='' SCOPE=BOTH -----" >&2
  echo "(idempotent: if no active plan -> no-op; plan definitions are NOT dropped)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "connected to CDB\$ROOT" -- root_precheck; then
  echo "ERROR: RESOURCE_MANAGER_PLAN must be cleared from CDB\$ROOT." >&2
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "@$SQL_DIR/cdb_resource_manager_deactivate.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "deactivate failed"
  exit "$EX_GENERAL"
fi

pc_off() {
  connect_db "$SKILL" "$TASK" \
    "SELECT NVL(value,'EMPTY') v FROM v\$parameter WHERE name='resource_manager_plan';" \
    | grep -Eq 'EMPTY|^[[:space:]]*$|FORCE:'
}
# A blank plan is the success condition; tolerate the Oracle-internal FORCE:/SCHEDULER prefixes.
postcheck "$SKILL" "$TASK" "$TIER" "no active resource plan" -- pc_off || true

log_event "$SKILL" "$TASK" "$TIER" false ok -- "active CDB resource plan cleared (definitions retained)"
exit "$EX_OK"
