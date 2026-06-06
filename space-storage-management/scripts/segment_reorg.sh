#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | candidates=T1 ; reorg=T2 (--dry-run default ; --execute)
#
# segment_reorg.sh - Online table/segment reorganization via ALTER TABLE ... MOVE ONLINE
# through the SQLcl saved connection dba_ai_conn (wallet). In-DB DDL in sql/segment_reorg.sql.
#
# Subcommands:
#   candidates             (T1, OBSERVE) rank reorg candidates by reclaimable space. Read-only.
#   reorg                  (T2, REVERSIBLE) MOVE ONLINE a table to a target tablespace, keeping
#                          indexes usable (UPDATE INDEXES) and rebuilding any UNUSABLE index online.
#                          Reversible: move it back; no data dropped. Needs free space (~size of
#                          the segment) in the target tablespace during the move (precheck).
#
# Idempotent-aware: moving a table already in the target tablespace simply re-packs it
# (still valid and safe); --dry-run is the default for reorg.
#
# Args:
#   --owner SCHEMA           table owner (required for reorg)
#   --table NAME             table name (required for reorg)
#   --target-ts TS           destination tablespace (default: current tablespace = in-place repack)
#   --no-indexes             skip the defensive online index rebuild loop
#   --owner-filter PAT       (candidates only) owner LIKE pattern, default %
#   --execute | --dry-run
#
# Secrets: wallet only. Online MOVE requires EE (online table redefinition feature).
# Stable across Oracle 19c & 23ai EE. See references/version-notes.md for LOB/partition caveats.

set -euo pipefail

SKILL="storage"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  candidates|reorg) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected candidates|reorg)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
SEG_OWNER=""; SEG_NAME=""; TGT_TS=""; DO_INDEXES="YES"; OWNER_FILTER="%"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)        SEG_OWNER="${2:?}"; shift 2 ;;
    --table)        SEG_NAME="${2:?}"; shift 2 ;;
    --target-ts)    TGT_TS="${2:?}"; shift 2 ;;
    --no-indexes)   DO_INDEXES="NO"; shift ;;
    --owner-filter) OWNER_FILTER="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ CANDIDATES (T1) ==============================
if [ "$SUBCMD" = "candidates" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "reorg candidates report (read-only)"
  if ! valid_ident "${OWNER_FILTER//%/A}"; then OWNER_FILTER="%"; fi  # keep % usable
  if ! connect_db "$SKILL" "reorg-candidates" "DEFINE SEG_OWNER=$OWNER_FILTER
@$SQL_DIR/reorg_candidates.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "reorg-candidates" "$TIER" false ok filter="$OWNER_FILTER" -- "reorg candidates reported"
  exit "$EX_OK"
fi

# ============================ REORG (T2) ===================================
TIER="T2"
TASK="seg-reorg"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "online MOVE table to defragment ; --dry-run default ; --execute to act"

if [ -z "$SEG_OWNER" ] || [ -z "$SEG_NAME" ]; then
  echo "ERROR: --owner and --table are required for reorg." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --owner/--table"
  exit "$EX_USAGE"
fi
if ! valid_ident "$SEG_OWNER" || ! valid_ident "$SEG_NAME"; then
  echo "ERROR: --owner/--table must be valid identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid owner/table"
  exit "$EX_USAGE"
fi

# Default target tablespace = current tablespace of the table (in-place repack).
resolve_target() {
  if [ -n "$TGT_TS" ]; then
    valid_ident "$TGT_TS" || { echo "ERROR: --target-ts invalid identifier." >&2; exit "$EX_USAGE"; }
    return 0
  fi
  TGT_TS="$(connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT tablespace_name FROM dba_tables WHERE owner=UPPER('$SEG_OWNER') AND table_name=UPPER('$SEG_NAME');" \
    | grep -Eo '^[A-Z][A-Z0-9_$#]+' | head -1)"
}

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  resolve_target || true
  echo "----- [dry-run] would run: ALTER TABLE \"$SEG_OWNER\".\"$SEG_NAME\" MOVE ONLINE TABLESPACE \"${TGT_TS:-<current>}\" UPDATE INDEXES -----" >&2
  [ "$DO_INDEXES" = "YES" ] && echo "  + defensively REBUILD ONLINE any UNUSABLE indexes" >&2
  echo "  (reversible: move back to the original tablespace; needs ~segment-size free in target during move)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$SEG_OWNER" table="$SEG_NAME" target="${TGT_TS:-current}" -- "dry-run preview; --execute to reorg"
  exit "$EX_OK"
fi

resolve_target
if [ -z "$TGT_TS" ]; then
  echo "ERROR: could not resolve target tablespace (table not found?)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "target tablespace unresolved"
  exit "$EX_PRECHECK"
fi

# ---- precheck: target free space >= segment size (the move needs a fresh copy) ----
reorg_precheck() {
  # free_mb in target >= segment_mb of the table; both via dba_* through connect_db.
  local out
  out="$(connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT CASE WHEN free_mb >= seg_mb THEN 'OK_SPACE' ELSE 'NO_SPACE' END
FROM (
  SELECT (SELECT NVL(SUM(bytes),0)/1048576 FROM dba_free_space WHERE tablespace_name=UPPER('$TGT_TS')) free_mb,
         (SELECT NVL(SUM(bytes),0)/1048576 FROM dba_segments WHERE owner=UPPER('$SEG_OWNER') AND segment_name=UPPER('$SEG_NAME') AND segment_type='TABLE') seg_mb
  FROM dual);")"
  printf '%s' "$out" | grep -q 'OK_SPACE'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "free space in $TGT_TS >= segment size" -- reorg_precheck; then
  echo "HINT: grow $TGT_TS (bigfile_manage.sh resize / add datafile) or pick a larger --target-ts." >&2
  exit "$EX_PRECHECK"
fi

# ---- act ----
if ! connect_db "$SKILL" "$TASK" "DEFINE SEG_OWNER=$SEG_OWNER
DEFINE SEG_NAME=$SEG_NAME
DEFINE TGT_TS=$TGT_TS
DEFINE DO_INDEXES=$DO_INDEXES
@$SQL_DIR/segment_reorg.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$SEG_OWNER" table="$SEG_NAME" -- "online MOVE failed"
  exit "$EX_GENERAL"
fi

# ---- postcheck: table now in target TS and no UNUSABLE indexes remain ----
reorg_postcheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'TS='||tablespace_name FROM dba_tables WHERE owner=UPPER('$SEG_OWNER') AND table_name=UPPER('$SEG_NAME');
SELECT 'UNUSABLE='||COUNT(*) FROM dba_indexes WHERE table_owner=UPPER('$SEG_OWNER') AND table_name=UPPER('$SEG_NAME') AND status='UNUSABLE';")"
  printf '%s' "$out" | grep -qi "TS=$TGT_TS" && printf '%s' "$out" | grep -q 'UNUSABLE=0'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "$SEG_OWNER.$SEG_NAME in $TGT_TS, indexes usable" -- reorg_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false segment_reorg 1
log_event "$SKILL" "$TASK" "$TIER" false ok owner="$SEG_OWNER" table="$SEG_NAME" target="$TGT_TS" -- "table reorganized online"
exit "$EX_OK"
