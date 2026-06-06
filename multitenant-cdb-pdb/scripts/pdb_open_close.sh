#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | open/close a PDB ; --dry-run default ; --execute to act
#
# PDB open / close (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB DDL (ALTER PLUGGABLE DATABASE ... OPEN/CLOSE) runs through the SQLcl saved
# connection dba_ai_conn (wallet). No SYSDBA, no plaintext credentials.
#
# Idempotent: opening a PDB already in the requested mode -> NOOP; closing an already
# MOUNTED PDB -> NOOP (see sql/pdb_open_close.sql). Reversible: OPEN <-> CLOSE.
# This does NOT persist the state across CDB restart -- use save_pdb_state.sh for that.
#
# Usage:
#   pdb_open_close.sh --pdb NAME|ALL --action open|close
#                     [--open-mode "READ WRITE"|"READ ONLY"|UPGRADE] [--force]
#                     [--close-mode immediate|normal] [--execute]
#
# Defaults: --open-mode "READ WRITE", --close-mode immediate.
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

PDB_NAME=""; ACTION=""; OPEN_MODE="READ WRITE"; CLOSE_MODE="IMMEDIATE"; FORCE=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pdb)        PDB_NAME="${2:?}"; shift 2 ;;
    --action)     ACTION="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --open-mode)  OPEN_MODE="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --close-mode) CLOSE_MODE="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --force)      FORCE="FORCE"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="pdb-open-close"
require_dry_run "${ORIG_ARGS[@]}"

# Validate args.
if [ -z "$PDB_NAME" ] || [ -z "$ACTION" ]; then
  echo "ERROR: --pdb and --action are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --pdb/--action"
  usage; exit "$EX_USAGE"
fi
case "$ACTION" in OPEN|CLOSE) : ;; *) echo "ERROR: --action must be open|close" >&2; exit "$EX_USAGE" ;; esac
# PDB name: ALL or a valid identifier (no injection via name).
if [ "$PDB_NAME" != "ALL" ] && ! printf '%s' "$PDB_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --pdb '$PDB_NAME' is not a valid PDB identifier (or ALL)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid pdb name"
  exit "$EX_USAGE"
fi

TASK="pdb-$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')"
print_banner "$TIER" "REVERSIBLE" "$ACTION PDB $PDB_NAME ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$ACTION" = "OPEN" ]; then
    echo "----- [dry-run] would run: ALTER PLUGGABLE DATABASE $PDB_NAME OPEN $OPEN_MODE ${FORCE} -----" >&2
  else
    echo "----- [dry-run] would run: ALTER PLUGGABLE DATABASE $PDB_NAME CLOSE $CLOSE_MODE -----" >&2
  fi
  echo "(idempotent: if already in the target mode, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop pdb="$PDB_NAME" action="$ACTION" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: connection reachable + (for ALL) at least the seed/root present.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

DEFS="PDB_NAME=$PDB_NAME
DEFINE PDB_ACTION=$ACTION
DEFINE OPEN_MODE=$OPEN_MODE
DEFINE CLOSE_MODE=$CLOSE_MODE
DEFINE FORCE_OPEN=$FORCE"

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFS
@$SQL_DIR/pdb_open_close.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" pdb="$PDB_NAME" -- "$ACTION failed"
  exit "$EX_GENERAL"
fi

# Postcheck: confirm resulting mode. For OPEN expect not MOUNTED; for CLOSE expect MOUNTED.
pc() {
  if [ "$ACTION" = "OPEN" ]; then
    connect_db "$SKILL" "$TASK" \
      "SELECT open_mode FROM v\$pdbs WHERE ('$PDB_NAME'='ALL' AND con_id>2) OR name=UPPER('$PDB_NAME');" \
      | grep -Eq 'READ (WRITE|ONLY)|MIGRATE'
  else
    ! connect_db "$SKILL" "$TASK" \
      "SELECT open_mode FROM v\$pdbs WHERE ('$PDB_NAME'='ALL' AND con_id>2) OR name=UPPER('$PDB_NAME');" \
      | grep -Eq 'READ (WRITE|ONLY)|MIGRATE'
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "PDB $PDB_NAME in expected mode" -- pc; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok pdb="$PDB_NAME" action="$ACTION" -- "PDB $ACTION ensured"
exit "$EX_OK"
