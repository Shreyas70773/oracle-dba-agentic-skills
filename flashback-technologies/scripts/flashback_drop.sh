#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; undrop=T2 (--dry-run default ; --execute to act)
#
# Flashback Drop = recover a table that was DROPped (and is still in the recyclebin) back to
# a live object via FLASHBACK TABLE ... TO BEFORE DROP. Low blast radius and reversible (you
# can DROP it again), so undrop is T2: --dry-run default, --execute to act.
#
# Subcommands:
#   list   [--table NAME|ALL]                (T1, OBSERVE) list dropped objects in the recyclebin.
#                                            Read-only; runs immediately. Default --table ALL.
#   undrop --table ORIGINAL_NAME             (T2, REVERSIBLE) FLASHBACK TABLE ... TO BEFORE DROP.
#          [--owner SCHEMA] [--rename NEW]   Idempotent: if already live and nothing in the bin
#          [--execute]                       -> no-op. --owner defaults to the connection schema.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Recyclebin must be ON (the default) for objects to be recoverable.
#
# Usage:
#   flashback_drop.sh list
#   flashback_drop.sh list --table EMPLOYEES
#   flashback_drop.sh undrop --table EMPLOYEES [--owner HR] [--rename EMPLOYEES_RESTORED] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|undrop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|undrop)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
OWNER="" TABLE="ALL" RENAME="NONE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)   OWNER="${2:?}"; shift 2 ;;
    --table)   TABLE="${2:?}"; shift 2 ;;
    --rename)  RENAME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "fb-drop-$SUBCMD" T1 false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  TASK="fb-drop-list"
  print_banner "$TIER" "OBSERVE" "list recyclebin (dropped objects available for undrop)"
  if [ "$TABLE" != "ALL" ] && ! valid_ident "$TABLE"; then
    echo "ERROR: --table must be a valid Oracle identifier or ALL." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid --table"
    exit "$EX_USAGE"
  fi
  if ! connect_db "$SKILL" "$TASK" "DEFINE FB_TABLE=$TABLE
@$SQL_DIR/recyclebin_list.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok table="$TABLE" -- "recyclebin listed"
  exit "$EX_OK"
fi

# ============================ UNDROP (T2) ==================================
TIER="T2"
TASK="fb-drop"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "FLASHBACK TABLE TO BEFORE DROP ; --dry-run default ; --execute to act"

if [ -z "$TABLE" ] || [ "$TABLE" = "ALL" ]; then
  echo "ERROR: undrop requires a specific --table (the ORIGINAL name)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "undrop without specific --table"
  exit "$EX_USAGE"
fi
if ! valid_ident "$TABLE"; then
  echo "ERROR: --table must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --table"
  exit "$EX_USAGE"
fi
if [ -n "$OWNER" ] && ! valid_ident "$OWNER"; then
  echo "ERROR: --owner must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --owner"
  exit "$EX_USAGE"
fi
if [ "$RENAME" != "NONE" ] && ! valid_ident "$RENAME"; then
  echo "ERROR: --rename must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --rename"
  exit "$EX_USAGE"
fi

# Default owner = the connection's own schema (USER) when not supplied.
EFFECTIVE_OWNER="$OWNER"
if [ -z "$EFFECTIVE_OWNER" ]; then
  EFFECTIVE_OWNER="$(connect_db "$SKILL" "$TASK" "SET HEADING OFF
SELECT USER FROM dual;" 2>/dev/null | grep -Eo '^[A-Z][A-Z0-9_$#]*' | head -n1 || true)"
fi
if [ -z "$EFFECTIVE_OWNER" ]; then
  echo "ERROR: could not resolve owner (pass --owner)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "owner unresolved"
  exit "$EX_CONNECT"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$RENAME" = "NONE" ]; then
    echo "----- [dry-run] would run: FLASHBACK TABLE \"$EFFECTIVE_OWNER\".\"$TABLE\" TO BEFORE DROP -----" >&2
  else
    echo "----- [dry-run] would run: FLASHBACK TABLE \"$EFFECTIVE_OWNER\".\"$TABLE\" TO BEFORE DROP RENAME TO \"$RENAME\" -----" >&2
  fi
  echo "(idempotent: if already live and nothing matching is in the recyclebin, this is a no-op)" >&2
  echo "TIP: run 'flashback_drop.sh list --table $TABLE' first to confirm the version to restore." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$EFFECTIVE_OWNER" table="$TABLE" -- "dry-run preview; --execute to undrop"
  exit "$EX_OK"
fi

# Precheck: something to undrop OR already live (idempotent no-op handled in SQL).
fb_drop_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT (SELECT COUNT(*) FROM dba_recyclebin WHERE owner=UPPER('$EFFECTIVE_OWNER') AND UPPER(original_name)=UPPER('$TABLE') AND type='TABLE')
          + (SELECT COUNT(*) FROM dba_tables WHERE owner=UPPER('$EFFECTIVE_OWNER') AND table_name=UPPER('$TABLE')) AS c FROM dual;" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "object recoverable or already live" -- fb_drop_precheck; then
  exit "$EX_PRECHECK"
fi

DEFINES="DEFINE FB_OWNER=$EFFECTIVE_OWNER
DEFINE FB_TABLE=$TABLE
DEFINE FB_RENAME=$RENAME
@$SQL_DIR/flashback_drop.sql"
if ! connect_db "$SKILL" "$TASK" "$DEFINES"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" owner="$EFFECTIVE_OWNER" table="$TABLE" -- "undrop failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the (possibly renamed) object is now live.
TARGET_NAME="$TABLE"; [ "$RENAME" != "NONE" ] && TARGET_NAME="$RENAME"
fb_drop_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_tables WHERE owner=UPPER('$EFFECTIVE_OWNER') AND table_name=UPPER('$TARGET_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "$EFFECTIVE_OWNER.$TARGET_NAME is live" -- fb_drop_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$EFFECTIVE_OWNER" table="$TARGET_NAME" -- "table restored from recyclebin"
exit "$EX_OK"
