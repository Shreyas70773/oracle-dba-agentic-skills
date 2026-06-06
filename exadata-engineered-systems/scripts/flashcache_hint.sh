#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | set a segment's CELL_FLASH_CACHE attribute ; --dry-run default ; --execute
#
# flashcache_hint.sh - In-DB half of Exadata Smart Flash Cache tuning: set a table's
# CELL_FLASH_CACHE storage attribute (KEEP | DEFAULT | NONE) so the cells pin/keep a hot
# segment in flash. REVERSIBLE: it is a metadata attribute on the segment; revert by
# setting it back to DEFAULT (the prior value is printed). It does NOT move data.
# Idempotent: if the attribute already equals the requested value -> no-op.
#
# Mechanism: sqlcl-mcp (run-sql) via sql/flashcache_hint_apply.sql through dba_ai_conn
# (wallet). No SYSDBA, no plaintext creds. The cell-side flashcache sizing/creation
# (cellcli CREATE/ALTER FLASHCACHE) is host-side and DESTRUCTIVE -> TIER 3
# references/runbooks.md#flashcache-tuning.
#
#   --dry-run (DEFAULT) report current attribute + the would-be ALTER; change nothing.
#   --execute           apply the attribute (idempotent: already-set -> no-op).
#
# Usage:
#   flashcache_hint.sh --owner HR --table EMP --mode KEEP [--execute]
#   flashcache_hint.sh --owner HR --table EMP --mode DEFAULT [--execute]   # revert
#
# Exit codes: see _common conventions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="flashcache-hint-l3"
TIER="T2"
SQL_DIR="$(cd "$SCRIPT_DIR/../sql" && pwd)"
SQL_FILE="$SQL_DIR/flashcache_hint_apply.sql"
RUNBOOK="references/runbooks.md#flashcache-tuning"

OWNER=""
TABLE=""
MODE=""

usage() { sed -n '2,30p' "$0" >&2; }

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)             OWNER="${2:?value required}"; shift 2 ;;
    --table)             TABLE="${2:?value required}"; shift 2 ;;
    --mode)              MODE="${2:?value required}"; shift 2 ;;
    --dry-run|--execute) shift ;;
    --help|-h)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "set CELL_FLASH_CACHE attribute ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Validate inputs (avoid injection via &1/&2/&3). MODE constrained to the allowed set.
ident_re='^[A-Za-z][A-Za-z0-9_$#]{0,127}$'
if [ -z "$OWNER" ] || [ -z "$TABLE" ] || [ -z "$MODE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--owner, --table and --mode are all required"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$OWNER" | grep -Eq "$ident_re" || ! printf '%s' "$TABLE" | grep -Eq "$ident_re"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid owner/table identifier"
  exit "$EX_USAGE"
fi
MODE_UC="$(printf '%s' "$MODE" | tr '[:lower:]' '[:upper:]')"
case "$MODE_UC" in
  KEEP|DEFAULT|NONE) : ;;
  *) log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--mode must be KEEP, DEFAULT or NONE"
     exit "$EX_USAGE" ;;
esac

run_sql() {
  connect_db "$SKILL" "$TASK" "DEFINE 1=\"$OWNER\"
DEFINE 2=\"$TABLE\"
DEFINE 3=\"$MODE_UC\"
@$SQL_FILE"
}

# Read-only current-attribute report (used in both modes).
report_current() {
  connect_db "$SKILL" "$TASK" \
    "SELECT owner, table_name, cell_flash_cache FROM dba_tables WHERE UPPER(owner)=UPPER('$OWNER') AND UPPER(table_name)=UPPER('$TABLE');"
}

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] Would run: ALTER TABLE \"$OWNER\".\"$TABLE\" STORAGE (CELL_FLASH_CACHE $MODE_UC)" >&2
  echo "[dry-run] (idempotent: if already $MODE_UC, the action is a no-op)" >&2
  echo "[dry-run] NOTE: cell-side flashcache sizing/creation (cellcli) is TIER 3: $RUNBOOK" >&2
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  report_current || true
  log_event "$SKILL" "$TASK" "$TIER" true noop seg="$OWNER.$TABLE" mode="$MODE_UC" -- "dry-run: reported current attribute; no change"
  exit "$EX_OK"
fi

# --execute
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok seg="$OWNER.$TABLE" mode="$MODE_UC" -- "applying CELL_FLASH_CACHE attribute (idempotent)"
set +e
OUT="$(run_sql)"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" seg="$OWNER.$TABLE" -- "CELL_FLASH_CACHE apply failed"
  exit "$rc"
fi

# A blocked outcome (table_not_found / bad_mode) is a precondition failure.
if printf '%s' "$OUT" | grep -q 'flashcache_apply_outcome=blocked'; then
  log_event "$SKILL" "$TASK" "$TIER" false blocked seg="$OWNER.$TABLE" mode="$MODE_UC" -- "apply blocked (table not found or bad mode); see output"
  exit "$EX_PRECHECK"
fi

# Postcheck: attribute now equals requested mode.
pc() {
  report_current | grep -qi "$MODE_UC"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "CELL_FLASH_CACHE=$MODE_UC on $OWNER.$TABLE" -- pc; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false flashcache_hint_applied 1
log_event "$SKILL" "$TASK" "$TIER" false ok seg="$OWNER.$TABLE" mode="$MODE_UC" -- "CELL_FLASH_CACHE attribute set (reversible: set DEFAULT to revert)"
exit "$EX_OK"
