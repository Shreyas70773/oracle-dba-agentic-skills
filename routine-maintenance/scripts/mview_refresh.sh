#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | refresh a single materialized view (DBMS_MVIEW.REFRESH, atomic)
#
# mview_refresh.sh - Refresh one named materialized view on Oracle 19c & 23ai (EE;
# single_instance / Data Guard) by running sql/mview_refresh.sql through the SQLcl saved
# connection dba_ai_conn (wallet) via connect_db.
#
# WHY T2 (reversible / low-blast-radius): a refresh re-derives the MV contents from its
# base tables; it never changes base data. atomic_refresh => TRUE means the MV is never
# seen empty mid-refresh. A wrong/partial refresh is corrected by refreshing again.
# Dry-run is DEFAULT (previews the refresh); --execute performs it.
#
# Idempotent: a FAST refresh of an already-FRESH MV with an empty log is effectively a
# no-op; re-running is always safe.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY.
#
# Options:
#   --owner OWNER   schema owning the MV (required)
#   --name NAME     materialized view name (required)
#   --method ?|F|C|P   refresh method: ?=force(default) F=fast C=complete P=fast-PCT
#   --execute       actually refresh (otherwise dry-run preview only)
#   --dry-run       force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="mview-refresh"
TIER="T2"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
OWNER=""; NAME=""; METHOD="?"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)             OWNER="${2:?}"; shift 2 ;;
    --name)              NAME="${2:?}"; shift 2 ;;
    --method)            METHOD="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "materialized view refresh (atomic) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$NAME" ]; then
  echo "ERROR: --owner and --name are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$NAME"; then
  echo "ERROR: --owner/--name must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
case "$METHOD" in ?|F|C|P|f|c|p) METHOD="$(printf '%s' "$METHOD" | tr '[:lower:]' '[:upper:]')" ;;
  *) echo "ERROR: --method must be one of ? F C P." >&2; exit "$EX_USAGE" ;;
esac

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: DBMS_MVIEW.REFRESH('$OWNER.$NAME', method=>'$METHOD', atomic_refresh=>TRUE) -----" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER" name="$NAME" method="$METHOD" -- "dry-run preview; --execute to refresh MV"
  exit "$EX_OK"
fi

# Precheck: MV exists.
mv_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'FOUND='||COUNT(*) FROM dba_mviews WHERE owner=UPPER('$OWNER') AND mview_name=UPPER('$NAME');" \
    | grep -Eq 'FOUND=[1-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "materialized view $OWNER.$NAME exists" -- mv_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" method="$METHOD" -- "refreshing materialized view"

if ! connect_db "$SKILL" "$TASK" "DEFINE MV_OWNER=$OWNER
DEFINE MV_NAME=$NAME
DEFINE MV_METHOD=$METHOD
@$SQL_DIR/mview_refresh.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "mview_refresh.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: MV staleness is FRESH (or N/A for never-refreshable types).
mv_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'STALE='||staleness FROM dba_mviews WHERE owner=UPPER('$OWNER') AND mview_name=UPPER('$NAME');" \
    | grep -Eqi 'STALE=(FRESH|UNKNOWN|UNUSABLE_IGNORED)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "MV $OWNER.$NAME is FRESH" -- mv_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false mview_refreshed 1
log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" method="$METHOD" -- "materialized view refresh complete"
exit "$EX_OK"
