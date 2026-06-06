#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | local hot clone / snapshot copy of a PDB ; --dry-run default ; --execute to act
#
# PDB clone / snapshot copy (L2) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB DDL (CREATE PLUGGABLE DATABASE <tgt> FROM <src> [SNAPSHOT COPY] ...) runs
# through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA, no plaintext.
#
# Creates a NEW PDB as a clone of an existing source PDB. A local hot clone needs the
# CDB in ARCHIVELOG mode + LOCAL UNDO; a SNAPSHOT COPY additionally needs copy-on-write
# capable storage (ACFS / ASM with snapshots / supported NFS). The new PDB is created
# MOUNTED; this wrapper then opens it READ WRITE (via pdb_open_close.sh, logged
# separately) unless --no-open is given.
#
# Idempotent (see sql/pdb_clone.sql): if the target PDB already exists -> NOOP (no DDL).
# Reversible by DROP PLUGGABLE DATABASE <tgt> INCLUDING DATAFILES, which is TIER 3
# (destructive) -> references/runbooks.md#pdb-drop. This wrapper only CREATES (+opens);
# it never drops.
#
# Usage:
#   pdb_clone.sh --src SRC_PDB --tgt NEW_PDB
#                [--kind full|snapshot] [--file-convert "from,to[,from,to...]"]
#                [--storage-max 50G] [--no-open] [--execute]
#
# Defaults: --kind full, open the clone READ WRITE after create.
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="multitenant"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; }

SRC=""; TGT=""; KIND="FULL"; FILE_CONV=""; STORAGE_MAX=""; NO_OPEN="no"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --src)          SRC="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --tgt)          TGT="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --kind)         KIND="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --file-convert) FILE_CONV="${2:?}"; shift 2 ;;
    --storage-max)  STORAGE_MAX="${2:?}"; shift 2 ;;
    --no-open)      NO_OPEN="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="pdb-clone"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$SRC" ] || [ -z "$TGT" ]; then
  echo "ERROR: --src and --tgt are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --src/--tgt"
  usage; exit "$EX_USAGE"
fi
case "$KIND" in FULL|SNAPSHOT) : ;; *) echo "ERROR: --kind must be full|snapshot" >&2; exit "$EX_USAGE" ;; esac
for n in "$SRC" "$TGT"; do
  if ! printf '%s' "$n" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: '$n' is not a valid PDB identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid pdb name"
    exit "$EX_USAGE"
  fi
done

print_banner "$TIER" "REVERSIBLE" "clone PDB $SRC -> $TGT ($KIND) ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: CREATE PLUGGABLE DATABASE $TGT FROM $SRC${KIND:+ $([ "$KIND" = SNAPSHOT ] && echo 'SNAPSHOT COPY')} -----" >&2
  [ -n "$FILE_CONV" ]   && echo "             FILE_NAME_CONVERT=($FILE_CONV)" >&2
  [ -n "$STORAGE_MAX" ] && echo "             STORAGE (MAXSIZE $STORAGE_MAX)" >&2
  [ "$NO_OPEN" = "no" ] && echo "----- [dry-run] then: ALTER PLUGGABLE DATABASE $TGT OPEN READ WRITE (via pdb_open_close.sh) -----" >&2
  echo "(idempotent: if target $TGT already exists, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop src="$SRC" tgt="$TGT" kind="$KIND" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: connection reachable + (for hot clone) ARCHIVELOG + LOCAL UNDO present.
# A local hot clone of an OPEN source PDB requires BOTH; verify both, not just one.
clone_precheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" \
    "SELECT 'LOGMODE='||log_mode FROM v\$database;
SELECT 'LOCALUNDO='||property_value FROM database_properties WHERE property_name='LOCAL_UNDO_ENABLED';")"
  printf '%s\n' "$out" | grep -q 'LOGMODE=ARCHIVELOG' \
    && printf '%s\n' "$out" | grep -Eqi 'LOCALUNDO=TRUE'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "ARCHIVELOG + LOCAL UNDO + reachable (hot clone)" -- clone_precheck; then
  echo "ERROR: local hot clone needs the CDB in ARCHIVELOG mode AND LOCAL UNDO enabled." >&2
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE SRC_PDB=$SRC
DEFINE TGT_PDB=$TGT
DEFINE CLONE_KIND=$KIND
DEFINE FILE_CONV=$FILE_CONV
DEFINE STORAGE_MAX=$STORAGE_MAX
@$SQL_DIR/pdb_clone.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" tgt="$TGT" -- "clone create failed"
  exit "$EX_GENERAL"
fi

# Postcheck: target now exists in CDB_PDBS.
pc_exists() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM cdb_pdbs WHERE UPPER(pdb_name)=UPPER('$TGT');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "clone $TGT present" -- pc_exists; then
  exit "$EX_POSTCHECK"
fi

# Open the freshly-created clone READ WRITE (separate, logged/postchecked step).
if [ "$NO_OPEN" = "no" ]; then
  if ! "$SCRIPT_DIR/pdb_open_close.sh" --pdb "$TGT" --action open --open-mode "READ WRITE" --execute; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" tgt="$TGT" -- "clone created but OPEN failed"
    exit "$EX_GENERAL"
  fi
fi

log_event "$SKILL" "$TASK" "$TIER" false ok src="$SRC" tgt="$TGT" kind="$KIND" -- "PDB clone ensured"
exit "$EX_OK"
