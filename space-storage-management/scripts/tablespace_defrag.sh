#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; coalesce/rebuild_idx=T2 (--dry-run default ; --execute)
#
# tablespace_defrag.sh - Non-destructive tablespace defragmentation via the SQLcl saved
# connection dba_ai_conn (wallet). In-DB DDL lives in sql/tablespace_defrag.sql; this wrapper
# validates inputs, enforces the dry-run default, prechecks (tablespace exists), runs the DDL,
# and postchecks free-extent fragmentation.
#
# Operations (--op):
#   info        (T1, OBSERVE)   report free-extent fragmentation. Read-only.
#   coalesce    (T2)            ALTER TABLESPACE <ts> COALESCE (merges adjacent free extents;
#                               LMT auto-coalesces, so a safe + idempotent no-op there).
#   rebuild_idx (T2)            REBUILD ONLINE any UNUSABLE indexes in the tablespace.
#
# NOTE: true *segment* defragmentation (reclaiming in-table dead space) is segment_reorg.sh
# (online MOVE, T2) or segment SHRINK (T3 -> references/runbooks.md#datafile-segment-shrink).
# This script only does the safe, reversible tablespace-level coalescing + online index rebuilds.
# Idempotent. --dry-run is the default for coalesce/rebuild_idx.
#
# Args:
#   --name NAME              tablespace name (required; must exist)
#   --op   OP                info|coalesce|rebuild_idx (default coalesce)
#   --execute | --dry-run
#
# Secrets: wallet only. Stable across Oracle 19c & 23ai EE.
# Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="ts-defrag"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

TS_NAME=""; DF_OP="coalesce"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name) TS_NAME="${2:?--name needs a value}"; shift 2 ;;
    --op)   DF_OP="${2:?--op needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

DF_OP="$(printf '%s' "$DF_OP" | tr '[:upper:]' '[:lower:]')"
case "$DF_OP" in info|coalesce|rebuild_idx) : ;;
  *) echo "ERROR: --op must be info|coalesce|rebuild_idx" >&2; exit "$EX_USAGE" ;; esac

if [ -z "$TS_NAME" ]; then
  echo "ERROR: --name is required." >&2
  log_event "$SKILL" "$TASK" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$TS_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --name '$TS_NAME' is not a valid tablespace identifier." >&2
  log_event "$SKILL" "$TASK" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid tablespace name"
  exit "$EX_USAGE"
fi

if [ "$DF_OP" = info ]; then TIER="T1"; print_banner "$TIER" "OBSERVE" "tablespace fragmentation info (read-only)";
else TIER="T2"; print_banner "$TIER" "REVERSIBLE" "tablespace $DF_OP ; --dry-run default ; --execute to act"; fi
require_dry_run "${ORIG_ARGS[@]}"

DF_OP_U="$(printf '%s' "$DF_OP" | tr '[:lower:]' '[:upper:]')"
TS_NAME_U="$(printf '%s' "$TS_NAME" | tr '[:lower:]' '[:upper:]')"
build_defines() {
  cat <<EOF
DEFINE TS_NAME=$TS_NAME
DEFINE DF_OP=$1
@$SQL_DIR/tablespace_defrag.sql
EOF
}

# ---- precheck: connection reachable + tablespace exists (anchored exact match) ----
df_precheck() {
  connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL ts_exists=' || tablespace_name FROM dba_tablespaces WHERE tablespace_name=UPPER('$TS_NAME');" \
    | grep -q "KEYVAL ts_exists=$TS_NAME_U\$"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "tablespace $TS_NAME exists" -- df_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- INFO (read-only): runs now, even in dry-run ----
if [ "$DF_OP" = info ]; then
  connect_db "$SKILL" "$TASK" "$(build_defines INFO)"
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok name="$TS_NAME" -- "fragmentation info reported"
  exit "$EX_OK"
fi

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $DF_OP tablespace '$TS_NAME' via SQLcl (dba_ai_conn) -----" >&2
  case "$DF_OP" in
    coalesce)    echo "  ALTER TABLESPACE \"$TS_NAME\" COALESCE (LMT auto-coalesces; safe + idempotent)" >&2 ;;
    rebuild_idx) echo "  REBUILD ONLINE any UNUSABLE indexes in \"$TS_NAME\" (no-op if none)" >&2 ;;
  esac
  log_event "$SKILL" "$TASK" "$TIER" true noop name="$TS_NAME" op="$DF_OP" -- "preview only; --execute to act"
  exit "$EX_OK"
fi

# ---- act ----
log_event "$SKILL" "$TASK" "$TIER" false ok name="$TS_NAME" op="$DF_OP" -- "applying $DF_OP"
set +e
OUT="$(connect_db "$SKILL" "$TASK" "$(build_defines "$DF_OP_U")")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" name="$TS_NAME" op="$DF_OP" -- "$DF_OP failed"
  exit "$rc"
fi
if printf '%s\n' "$OUT" | grep -qi '^NOOP:'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop name="$TS_NAME" op="$DF_OP" -- "nothing to do; idempotent no-op"
  exit "$EX_OK"
fi

# ---- postcheck: tablespace still reports a free-space row (coalesce) or no UNUSABLE idx remains ----
if [ "$DF_OP" = rebuild_idx ]; then
  df_post() { connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL unusable=' || TO_CHAR(COUNT(*)) FROM dba_indexes
 WHERE tablespace_name=UPPER('$TS_NAME') AND status='UNUSABLE';" | grep -q 'KEYVAL unusable=0$'; }
  POST_DESC="no UNUSABLE indexes remain in $TS_NAME"
else
  df_post() { connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL freespace_rows=' || TO_CHAR(COUNT(*)) FROM dba_free_space WHERE tablespace_name=UPPER('$TS_NAME');" \
    | grep -Eq 'KEYVAL freespace_rows=[0-9]+'; }
  POST_DESC="free-space accounting readable for $TS_NAME after coalesce"
fi
if ! postcheck "$SKILL" "$TASK" "$TIER" "$POST_DESC" -- df_post; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false "ts_defrag_${DF_OP}" 1
log_event "$SKILL" "$TASK" "$TIER" false ok name="$TS_NAME" op="$DF_OP" -- "tablespace $DF_OP applied and verified"
exit "$EX_OK"
