#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; add/drop=T2 (--dry-run default ; --execute to act)
#
# Partitioning maintenance (L3 family) -- the SAFE, REVERSIBLE part on an ALREADY
# partitioned table: pre-create the next RANGE/LIST partition (add) or drop a (normally
# empty) partition (drop). Routine maintenance, not a design change.
#
# CONVERTING a heap (non-partitioned) table to partitioned -- a whole-segment rewrite
# via ONLINE REDEFINITION / MODIFY ... PARTITION BY -- is structural/high-blast and
# TIER 3 -> references/runbooks.md#partition-convert (never self-executes). Partition
# STRATEGY DESIGN (key choice, interval, subpartitioning, compression tiering) is an
# L3 design task -> references/runbooks.md#partition-strategy.
#
# Subcommands:
#   report                                          (T1) read-only partitioning inventory
#   add  --owner O --table T --name P --type RANGE|LIST --high-value V  (T2) ADD PARTITION
#   drop --owner O --table T --name P [--update-indexes yes|no]         (T2) DROP PARTITION
#        Drop requires --confirm-drop with --execute. A partition that CONTAINS ROWS is
#        refused unless --allow-data-loss is ALSO given (dropping deletes that data).
#
# Idempotent: add of an existing partition name -> no-op; add on an INTERVAL table -> no-op
# (Oracle auto-creates); drop of a missing partition -> no-op.
#
# Usage:
#   partition_maint.sh report
#   partition_maint.sh add  --owner SALES --table FACT_SALES --name P_2026_08 --type RANGE \
#                           --high-value "TO_DATE('2026-09-01','YYYY-MM-DD')" [--execute]
#   partition_maint.sh drop --owner SALES --table FACT_SALES --name P_2026_01 \
#                           --update-indexes yes --confirm-drop [--allow-data-loss] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="advanced-features"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  report|add|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected report|add|drop)." >&2; usage; exit "$EX_USAGE" ;;
esac

# ============================ REPORT (T1) =================================
if [ "$SUBCMD" = "report" ]; then
  TIER="T1"; TASK="partition-report-l1"
  SQL_FILE="$SQL_DIR/partition_report.sql"
  print_banner "$TIER" OBSERVE "read-only partitioning inventory"
  if [ ! -f "$SQL_FILE" ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
    exit "$EX_GENERAL"
  fi
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  set +e
  REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "partition report query failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  pt="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL partitioned_tables=\([^ ]*\).*/\1/p' | tail -1)"
  unu="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL unusable_part_indexes=\([^ ]*\).*/\1/p' | tail -1)"
  [ -n "${pt:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false partitioned_tables "$pt"
  [ -n "${unu:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false unusable_part_indexes "$unu"
  if [ -n "${unu:-}" ] && [ "${unu%.*}" -gt 0 ] 2>/dev/null; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=unusable_part_indexes count="$unu" -- "UNUSABLE partition indexes present (rebuild needed)"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "partition report complete"
  exit "$EX_OK"
fi

# ============================ ADD / DROP (T2) =============================
TIER="T2"; TASK="partition-$SUBCMD"

ORIG_ARGS=("$@")
OWNER=""; TABLE=""; PNAME=""; PTYPE=""; HVAL=""; UPD_IDX="yes"
CONFIRM_DROP="no"; ALLOW_LOSS="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)          OWNER="${2:?}"; shift 2 ;;
    --table)          TABLE="${2:?}"; shift 2 ;;
    --name)           PNAME="${2:?}"; shift 2 ;;
    --type)           PTYPE="${2:?}"; shift 2 ;;
    --high-value)     HVAL="${2:?}"; shift 2 ;;
    --update-indexes) UPD_IDX="${2:?}"; shift 2 ;;
    --confirm-drop)   CONFIRM_DROP="yes"; shift ;;
    --allow-data-loss) ALLOW_LOSS="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

validate_ident() {
  if [ -z "$2" ]; then
    echo "ERROR: --$1 is required." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --$1"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$2" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --$1 '$2' is not a valid Oracle identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier --$1"
    exit "$EX_USAGE"
  fi
}

require_dry_run "${ORIG_ARGS[@]}"
validate_ident owner "$OWNER"
validate_ident table "$TABLE"
validate_ident name  "$PNAME"
OWNER_UC="$(printf '%s' "$OWNER" | tr '[:lower:]' '[:upper:]')"
TABLE_UC="$(printf '%s' "$TABLE" | tr '[:lower:]' '[:upper:]')"
PNAME_UC="$(printf '%s' "$PNAME" | tr '[:lower:]' '[:upper:]')"
UPD_UC="$(printf '%s' "$UPD_IDX" | tr '[:lower:]' '[:upper:]')"
case "$UPD_UC" in YES|NO) : ;; *) echo "ERROR: --update-indexes must be yes|no." >&2; exit "$EX_USAGE" ;; esac

if [ "$SUBCMD" = "add" ]; then
  PTYPE_UC="$(printf '%s' "$PTYPE" | tr '[:lower:]' '[:upper:]')"
  case "$PTYPE_UC" in RANGE|LIST) : ;; *) echo "ERROR: --type must be RANGE|LIST." >&2; exit "$EX_USAGE" ;; esac
  if [ -z "$HVAL" ]; then echo "ERROR: --high-value is required for add." >&2; exit "$EX_USAGE"; fi
  # Reject a high-value that smells like a credential pattern (defense in depth; it is a SQL fragment).
  if printf '%s' "$HVAL" | grep -Eq '/[^ @]+@'; then
    echo "ERROR: --high-value looks like it contains credentials; refusing." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "credential-like high-value"
    exit "$EX_SECRET"
  fi
  print_banner "$TIER" "REVERSIBLE" "ADD partition (empty; droppable) ; --dry-run default ; --execute to act"
  SQL_FILE="$SQL_DIR/partition_add.sql"
else
  print_banner "$TIER" "REVERSIBLE" "DROP partition (rollback companion; data loss if non-empty) ; --dry-run default ; --execute to act"
  SQL_FILE="$SQL_DIR/partition_drop.sql"
  echo "********************************************************************************" >&2
  echo "WARNING: dropping a partition that CONTAINS ROWS permanently DELETES that data." >&2
  echo "         Recover only via backup/Flashback. --allow-data-loss is required to drop" >&2
  echo "         a non-empty partition. An empty partition drop is a clean rollback of add." >&2
  echo "********************************************************************************" >&2
fi

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$SUBCMD" = "add" ]; then
    echo "----- [dry-run] would run: ALTER TABLE \"$OWNER_UC\".\"$TABLE_UC\" ADD PARTITION \"$PNAME_UC\" ($PTYPE_UC -> $HVAL) -----" >&2
  else
    echo "----- [dry-run] would run: ALTER TABLE \"$OWNER_UC\".\"$TABLE_UC\" DROP PARTITION \"$PNAME_UC\"${UPD_UC:+ (update_indexes=$UPD_UC)} -----" >&2
  fi
  echo "(idempotent: add of an existing/auto-interval partition or drop of a missing one -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER_UC" table="$TABLE_UC" partition="$PNAME_UC" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: table exists and is partitioned.
part_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) FROM dba_part_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
    | grep -Eq '(^| )1( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "$OWNER_UC.$TABLE_UC is a partitioned table" -- part_precheck; then
  echo "PRECHECK FAILED: $OWNER_UC.$TABLE_UC is not a partitioned table." >&2
  echo "  To convert a heap table to partitioned (structural, TIER 3): references/runbooks.md#partition-convert" >&2
  exit "$EX_PRECHECK"
fi

if [ "$SUBCMD" = "drop" ]; then
  # Extra confirmation required for the destructive drop.
  if [ "$CONFIRM_DROP" != "yes" ]; then
    echo "ERROR: dropping a partition requires --confirm-drop in addition to --execute." >&2
    log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_USAGE" partition="$PNAME_UC" -- "drop blocked: --confirm-drop missing"
    exit "$EX_USAGE"
  fi
  # If the partition has rows, require --allow-data-loss.
  ROWS="$(connect_db "$SKILL" "$TASK" \
    "SELECT NVL(num_rows,0) FROM dba_tab_partitions WHERE table_owner='$OWNER_UC' AND table_name='$TABLE_UC' AND partition_name='$PNAME_UC';" \
    | grep -Eo '[0-9]+' | tail -1 || true)"
  if [ -n "${ROWS:-}" ] && [ "$ROWS" -gt 0 ] 2>/dev/null && [ "$ALLOW_LOSS" != "yes" ]; then
    echo "ERROR: partition $PNAME_UC reports ~$ROWS rows (stale stats may differ). Dropping deletes that data." >&2
    echo "       Re-run with --allow-data-loss to proceed, or detach/export the data first." >&2
    log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_USAGE" partition="$PNAME_UC" rows="$ROWS" -- "drop blocked: non-empty partition without --allow-data-loss"
    exit "$EX_USAGE"
  fi
fi

# Action.
if [ "$SUBCMD" = "add" ]; then
  CONNECT_DEFS="DEFINE TGT_OWNER=$OWNER_UC
DEFINE TGT_TABLE=$TABLE_UC
DEFINE PART_NAME=$PNAME_UC
DEFINE PART_TYPE=$PTYPE_UC
DEFINE HIGH_VALUE=$HVAL"
else
  CONNECT_DEFS="DEFINE TGT_OWNER=$OWNER_UC
DEFINE TGT_TABLE=$TABLE_UC
DEFINE PART_NAME=$PNAME_UC
DEFINE UPDATE_INDEXES=$UPD_UC"
fi

if ! connect_db "$SKILL" "$TASK" "$CONNECT_DEFS
@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$OWNER_UC" table="$TABLE_UC" partition="$PNAME_UC" -- "partition $SUBCMD failed"
  exit "$EX_GENERAL"
fi

# Postcheck: presence/absence of the partition reflects intent.
if [ "$SUBCMD" = "add" ]; then
  part_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) FROM dba_tab_partitions WHERE table_owner='$OWNER_UC' AND table_name='$TABLE_UC' AND partition_name='$PNAME_UC';" \
      | grep -Eq '(^| )1( |$)'
  }
  POST_DESC="partition $PNAME_UC present"
else
  part_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) FROM dba_tab_partitions WHERE table_owner='$OWNER_UC' AND table_name='$TABLE_UC' AND partition_name='$PNAME_UC';" \
      | grep -Eq '(^| )0( |$)'
  }
  POST_DESC="partition $PNAME_UC removed"
fi
if ! postcheck "$SKILL" "$TASK" "$TIER" "$POST_DESC" -- part_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER_UC" table="$TABLE_UC" partition="$PNAME_UC" -- "partition $SUBCMD ensured"
exit "$EX_OK"
