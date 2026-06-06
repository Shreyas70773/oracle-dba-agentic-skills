#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | persist/discard a PDB open-mode across CDB restart ; --dry-run default ; --execute to act
#
# Save PDB state (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB DDL (ALTER PLUGGABLE DATABASE ... SAVE/DISCARD STATE) runs through the SQLcl
# saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext credentials.
#
# SAVE STATE captures whatever a PDB's CURRENT open mode is, so that after a CDB
# restart the PDB is automatically re-opened to that mode (instead of staying
# MOUNTED). DISCARD STATE removes that persistence (PDB reverts to MOUNTED on
# restart). On Data Guard, run on the PRIMARY -- the standby honours the saved
# state after a role transition.
#
# Idempotent (see sql/pdb_save_state.sql): SAVE when a saved state already exists
# -> NOOP; DISCARD when none exists -> NOOP. Reversible: SAVE <-> DISCARD.
#
# Because SAVE STATE captures the CURRENT mode, pass --ensure-open <mode> to first
# open the PDB to the desired mode (delegated to pdb_open_close.sh, logged/postchecked
# separately) and only THEN save it. Without --ensure-open, whatever mode the PDB is
# in now is what gets saved.
#
# Usage:
#   save_pdb_state.sh --pdb NAME|ALL --action save|discard
#                     [--ensure-open "READ WRITE"|"READ ONLY"] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

PDB_NAME=""; ACTION=""; ENSURE_OPEN=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pdb)         PDB_NAME="${2:?}"; shift 2 ;;
    --action)      ACTION="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --ensure-open) ENSURE_OPEN="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="pdb-save-state"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$PDB_NAME" ] || [ -z "$ACTION" ]; then
  echo "ERROR: --pdb and --action are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --pdb/--action"
  usage; exit "$EX_USAGE"
fi
case "$ACTION" in SAVE|DISCARD) : ;; *) echo "ERROR: --action must be save|discard" >&2; exit "$EX_USAGE" ;; esac
if [ "$PDB_NAME" != "ALL" ] && ! printf '%s' "$PDB_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --pdb '$PDB_NAME' is not a valid PDB identifier (or ALL)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid pdb name"
  exit "$EX_USAGE"
fi

TASK="pdb-state-$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')"
print_banner "$TIER" "REVERSIBLE" "$ACTION STATE for PDB $PDB_NAME ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  [ -n "$ENSURE_OPEN" ] && echo "----- [dry-run] would first: ALTER PLUGGABLE DATABASE $PDB_NAME OPEN $ENSURE_OPEN (via pdb_open_close.sh) -----" >&2
  echo "----- [dry-run] would run: ALTER PLUGGABLE DATABASE $PDB_NAME $ACTION STATE -----" >&2
  echo "(idempotent: SAVE when already saved / DISCARD when none -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop pdb="$PDB_NAME" action="$ACTION" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: connection reachable.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# Optional: ensure the PDB is open to the desired mode FIRST (SAVE captures current mode).
if [ -n "$ENSURE_OPEN" ] && [ "$ACTION" = "SAVE" ]; then
  if ! "$SCRIPT_DIR/pdb_open_close.sh" --pdb "$PDB_NAME" --action open --open-mode "$ENSURE_OPEN" --execute; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" pdb="$PDB_NAME" -- "pre-open before SAVE STATE failed"
    exit "$EX_GENERAL"
  fi
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE PDB_NAME=$PDB_NAME
DEFINE STATE_ACTION=$ACTION
@$SQL_DIR/pdb_save_state.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" pdb="$PDB_NAME" -- "$ACTION STATE failed"
  exit "$EX_GENERAL"
fi

# Postcheck: SAVE -> a saved state row exists; DISCARD -> none for that PDB.
pc() {
  local out
  out="$(connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_pdb_saved_states s JOIN v\$pdbs p ON p.con_id=s.con_id
     WHERE ('$PDB_NAME'='ALL' AND p.con_id>2 AND p.name<>'PDB\$SEED') OR p.name=UPPER('$PDB_NAME');")"
  if [ "$ACTION" = "SAVE" ]; then
    printf '%s\n' "$out" | grep -Eq '(^| )[1-9][0-9]*( |$)'
  else
    printf '%s\n' "$out" | grep -Eq '(^| )0( |$)'
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "PDB $PDB_NAME saved-state $ACTION verified" -- pc; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok pdb="$PDB_NAME" action="$ACTION" -- "PDB $ACTION STATE ensured"
exit "$EX_OK"
