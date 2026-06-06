#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | eligibility=T1 read-only ; set-attribute=T2 (--dry-run default ; --execute to act)
#
# Hybrid Columnar Compression (HCC) implementation (L3). HCC physically compresses
# only on Oracle-engineered/qualified storage (Exadata, ExaCC, ZFS Storage Appliance,
# qualified Pure/Oracle arrays); on other storage the DDL sets an attribute but loads
# silently fall back to no HCC.
#
# This wrapper handles the SAFE, REVERSIBLE part: setting the segment COMPRESS FOR
# attribute (affects FUTURE direct-path loads only). The high-blast BULK SEGMENT MOVE
# / online redefinition that rewrites EXISTING rows into columnar format is structural
# and TIER 3 -> references/runbooks.md#hcc-bulk-move (never self-executes).
#
# Subcommands:
#   eligibility                                   (T1) read-only: storage qualification + candidate report
#   set-attribute --owner O --table T --level L   (T2) ALTER TABLE ... COLUMN STORE COMPRESS FOR <level>
#                                                      level: QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH
#
# Idempotent: attribute already at requested level -> no-op (SQL detects + prints noop).
# Reversible: ALTER TABLE ... NOCOMPRESS clears the attribute (rollback below in disable
# of oltp_compression is NOT for HCC; use NOCOMPRESS via set-attribute is N/A -- to clear,
# follow runbook). The wrapper warns when storage is not HCC-qualified.
#
# Usage:
#   hcc_compression.sh eligibility
#   hcc_compression.sh set-attribute --owner SALES --table FACT_ARCHIVE --level QUERY_HIGH [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="advanced-features"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  eligibility|set-attribute) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected eligibility|set-attribute)." >&2; usage; exit "$EX_USAGE" ;;
esac

# ============================ ELIGIBILITY (T1) ============================
if [ "$SUBCMD" = "eligibility" ]; then
  TIER="T1"; TASK="hcc-eligibility-l1"
  SQL_FILE="$SQL_DIR/hcc_eligibility_report.sql"
  print_banner "$TIER" OBSERVE "read-only HCC eligibility + storage qualification probe"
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
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "HCC eligibility query failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  cells="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL exadata_cells=\([^ ]*\).*/\1/p' | tail -1)"
  [ -n "${cells:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false exadata_cells "$cells"
  if [ "${cells:-0}" = "0" ]; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=no_hcc_qualified_storage -- "no Exadata cells detected: HCC attribute will set but loads fall back to no HCC"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "HCC eligibility report complete"
  exit "$EX_OK"
fi

# ============================ SET-ATTRIBUTE (T2) ==========================
TIER="T2"; TASK="hcc-set-attribute"
SQL_FILE="$SQL_DIR/hcc_set_attribute.sql"

ORIG_ARGS=("$@")
OWNER=""; TABLE=""; LEVEL=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner) OWNER="${2:?}"; shift 2 ;;
    --table) TABLE="${2:?}"; shift 2 ;;
    --level) LEVEL="${2:?}"; shift 2 ;;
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

LEVEL_UC="$(printf '%s' "$LEVEL" | tr '[:lower:]' '[:upper:]')"
case "$LEVEL_UC" in
  QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH) : ;;
  *) echo "ERROR: --level must be QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH." >&2; exit "$EX_USAGE" ;;
esac

require_dry_run "${ORIG_ARGS[@]}"
validate_ident owner "$OWNER"
validate_ident table "$TABLE"
OWNER_UC="$(printf '%s' "$OWNER" | tr '[:lower:]' '[:upper:]')"
TABLE_UC="$(printf '%s' "$TABLE" | tr '[:lower:]' '[:upper:]')"

print_banner "$TIER" "REVERSIBLE" "set HCC attribute (FUTURE direct-path loads only) ; --dry-run default ; --execute to act"
echo "NOTE: this sets the HCC ATTRIBUTE only. EXISTING rows are NOT rewritten until a" >&2
echo "      bulk MOVE/redefinition -- that is TIER 3 (references/runbooks.md#hcc-bulk-move)." >&2
echo "      HCC physically compresses ONLY on Oracle-qualified storage (Exadata/ZFSSA/ExaCC)." >&2

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run on \"$OWNER_UC\".\"$TABLE_UC\": ALTER TABLE ... COLUMN STORE COMPRESS FOR ${LEVEL_UC/_/ } -----" >&2
  echo "(idempotent: if the attribute is already at this level, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER_UC" table="$TABLE_UC" level="$LEVEL_UC" -- "dry-run preview; --execute to set HCC attribute"
  exit "$EX_OK"
fi

# Precheck: table exists.
hcc_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
    | grep -Eq '(^| )1( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "table $OWNER_UC.$TABLE_UC exists" -- hcc_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE TGT_OWNER=$OWNER_UC
DEFINE TGT_TABLE=$TABLE_UC
DEFINE HCC_LEVEL=$LEVEL_UC
@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$OWNER_UC" table="$TABLE_UC" -- "HCC set-attribute failed"
  exit "$EX_GENERAL"
fi

# Postcheck: COMPRESS_FOR now reflects the requested level (DBA_TABLES stores e.g. 'QUERY HIGH').
EXPECT="${LEVEL_UC/_/ }"
hcc_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT NVL(compress_for,'NONE') FROM dba_tables WHERE owner='$OWNER_UC' AND table_name='$TABLE_UC';" \
    | grep -qi "$EXPECT"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "$OWNER_UC.$TABLE_UC compress_for=$EXPECT" -- hcc_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER_UC" table="$TABLE_UC" level="$LEVEL_UC" -- "HCC attribute set (existing rows unchanged; see runbook for bulk move)"
exit "$EX_OK"
