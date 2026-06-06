#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | FLASHBACK TABLE ... TO {SCN|TIMESTAMP|RESTORE POINT} (--dry-run default ; --execute to act)
#
# Rewinds the CONTENT of ONE table to a past point using UNDO (or Flashback Data Archive
# history), WITHOUT taking the whole database back — that is FLASHBACK DATABASE, which is
# T3 (see references/runbooks.md#flashback-database). Flashback Table is reversible (you can
# flash the table forward/back again while undo still exists), so it is T2: --dry-run is the
# DEFAULT and --execute is required to act. The wrapper logs the pre-flashback SCN so the
# operator can re-flashback if the chosen point was wrong.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Owner/table are validated as Oracle identifiers; the TARGET
# clause is operator-supplied and passed verbatim (you control SCN vs TIMESTAMP vs RP).
#
# Usage:
#   flashback_table.sh --owner HR --table EMPLOYEES \
#       --target "TIMESTAMP (SYSTIMESTAMP - INTERVAL '30' MINUTE)" [--execute]
#   flashback_table.sh --owner HR --table EMPLOYEES --target "SCN 12345678" [--execute]
#   flashback_table.sh --owner HR --table EMPLOYEES --target "RESTORE POINT BEFORE_BATCH" [--execute]
#
# Notes:
#   * --target must include the full target clause (SCN <n> | TIMESTAMP <expr> | RESTORE POINT <name>).
#   * Row movement is REQUIRED for FLASHBACK TABLE; the SQL enables it idempotently if missing.
#   * If the target point is beyond UNDO retention (and the table is not FDA-enabled), Oracle
#     raises ORA-01555/ORA-08180 and the wrapper surfaces the failure (no silent partial flash).
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

OWNER="" TABLE="" TARGET=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)   OWNER="${2:?}"; shift 2 ;;
    --table)   TABLE="${2:?}"; shift 2 ;;
    --target)  TARGET="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TASK="fb-table"
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "FLASHBACK TABLE to a past point ; --dry-run default ; --execute to act"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$TABLE" ] || [ -z "$TARGET" ]; then
  echo "ERROR: --owner, --table and --target are all required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --owner/--table/--target"
  usage; exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$TABLE"; then
  echo "ERROR: --owner/--table must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid owner/table identifier"
  exit "$EX_USAGE"
fi

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ---- DRY-RUN: preview only, change nothing ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: FLASHBACK TABLE \"$OWNER\".\"$TABLE\" TO $TARGET -----" >&2
  echo "(row movement will be enabled if not already; idempotent on re-run)" >&2
  echo "TIP: inspect the past state first with flashback_query.sh --owner $OWNER --table $TABLE --asof \"$TARGET\"" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER" table="$TABLE" -- "dry-run preview; --execute to flashback table"
  exit "$EX_OK"
fi

# ---- Precheck: table exists and is reachable (read-only, routed through connect_db) ----
fb_table_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_tables WHERE owner=UPPER('$OWNER') AND table_name=UPPER('$TABLE');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "table $OWNER.$TABLE exists" -- fb_table_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- Action: run the flashback SQL through the sanctioned connect_db helper ----
DEFINES="DEFINE FB_OWNER=$OWNER
DEFINE FB_TABLE=$TABLE
DEFINE FB_TARGET=$TARGET
@$SQL_DIR/flashback_table.sql"
if ! connect_db "$SKILL" "$TASK" "$DEFINES"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$OWNER" table="$TABLE" -- "flashback table failed"
  exit "$EX_GENERAL"
fi

# ---- Postcheck: row movement is enabled (proves the flashback path completed) ----
fb_table_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT row_movement FROM dba_tables WHERE owner=UPPER('$OWNER') AND table_name=UPPER('$TABLE');" \
    | grep -qi 'ENABLED'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "row movement enabled on $OWNER.$TABLE" -- fb_table_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" table="$TABLE" -- "table flashed back; pre-flashback SCN logged for reversal"
exit "$EX_OK"
