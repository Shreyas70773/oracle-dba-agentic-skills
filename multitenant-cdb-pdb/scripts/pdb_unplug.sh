#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | unplug a PDB to a manifest (PDB left as UNPLUGGED metadata) ; --dry-run default ; --execute to act
#
# PDB unplug (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB DDL (CLOSE + ALTER PLUGGABLE DATABASE ... UNPLUG INTO '<manifest>') runs
# through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# UNPLUG writes a manifest (.xml describing the datafiles, or a single .pdb archive
# that bundles the datafiles) and LEAVES the PDB defined in this CDB in UNPLUGGED
# state -- datafiles remain on disk. It is therefore REVERSIBLE: you can re-create
# the same PDB from the manifest, or change your mind before dropping. The DESTRUCTIVE
# follow-on (DROP PLUGGABLE DATABASE ... KEEP/INCLUDING DATAFILES, then PLUG on another
# CDB) is TIER 3 -> references/runbooks.md#pdb-plug. This wrapper ONLY closes + writes
# the manifest; it never drops.
#
# Idempotent (see sql/pdb_unplug.sql): if the PDB is already UNPLUGGED -> NOOP.
#
# Usage:
#   pdb_unplug.sh --pdb NAME --manifest /path/to/pdb.xml [--archive xml|pdb] [--execute]
#
# Defaults: --archive xml. For --archive pdb the manifest path should end in .pdb.
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

PDB_NAME=""; MANIFEST=""; ARCHIVE="XML"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pdb)      PDB_NAME="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --manifest) MANIFEST="${2:?}"; shift 2 ;;
    --archive)  ARCHIVE="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="pdb-unplug"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$PDB_NAME" ] || [ -z "$MANIFEST" ]; then
  echo "ERROR: --pdb and --manifest are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --pdb/--manifest"
  usage; exit "$EX_USAGE"
fi
case "$ARCHIVE" in XML|PDB) : ;; *) echo "ERROR: --archive must be xml|pdb" >&2; exit "$EX_USAGE" ;; esac
if ! printf '%s' "$PDB_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --pdb '$PDB_NAME' is not a valid PDB identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid pdb name"
  exit "$EX_USAGE"
fi
# Reject quote/inject characters in the manifest path.
case "$MANIFEST" in *"'"*|*'"'*) echo "ERROR: manifest path contains quote characters." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "unplug PDB $PDB_NAME -> $MANIFEST ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: ALTER PLUGGABLE DATABASE $PDB_NAME CLOSE IMMEDIATE (if open) -----" >&2
  echo "----- [dry-run] would run: ALTER PLUGGABLE DATABASE $PDB_NAME UNPLUG INTO '$MANIFEST' -----" >&2
  echo "(idempotent: if PDB already UNPLUGGED, the action is a no-op; PDB is NOT dropped)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop pdb="$PDB_NAME" manifest="$MANIFEST" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: connection reachable + manifest target directory exists & is writable
# (the DB server writes the file, but on single-instance the script host usually
#  shares the path; verify the directory exists where we can see it).
MANIFEST_DIR="$(dirname "$MANIFEST")"
mdir_precheck() { [ -d "$MANIFEST_DIR" ] && [ -w "$MANIFEST_DIR" ]; }
if ! precheck "$SKILL" "$TASK" "$TIER" "manifest dir writable: $MANIFEST_DIR" -- mdir_precheck; then
  echo "NOTE: if the DB server writes to a path not visible on this host, verify dir on the server instead." >&2
  exit "$EX_PRECHECK"
fi
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE PDB_NAME=$PDB_NAME
DEFINE MANIFEST=$MANIFEST
DEFINE ARCHIVE=$ARCHIVE
@$SQL_DIR/pdb_unplug.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" pdb="$PDB_NAME" -- "unplug failed"
  exit "$EX_GENERAL"
fi

# Postcheck: PDB now UNPLUGGED in CDB_PDBS.
pc() {
  connect_db "$SKILL" "$TASK" \
    "SELECT status FROM cdb_pdbs WHERE UPPER(pdb_name)=UPPER('$PDB_NAME');" \
    | grep -q 'UNPLUGGED'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "PDB $PDB_NAME is UNPLUGGED" -- pc; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok pdb="$PDB_NAME" manifest="$MANIFEST" -- "PDB unplugged to manifest (PDB left UNPLUGGED; plug/drop are T3)"
exit "$EX_OK"
