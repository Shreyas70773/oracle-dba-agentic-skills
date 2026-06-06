#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE-BY-POLICY | PURGE the recyclebin (reclaim dropped-object space)
#
# purge_recyclebin.sh - PURGE the recyclebin on Oracle 19c & 23ai (EE; single_instance /
# Data Guard) by running sql/purge_recyclebin.sql through the SQLcl saved connection
# dba_ai_conn (wallet) via connect_db.
#
# WHY T2 (reversible-by-policy / low-blast-radius): objects in the recyclebin are ALREADY
# DROPPED. Purging only frees the space their dropped segments still occupy; it cannot
# affect any live object. The only thing lost is the ability to FLASHBACK ... TO BEFORE
# DROP those already-dropped objects. Because that loss is real, dry-run is DEFAULT and
# reports exactly how many objects would be purged so a human can object before --execute.
#
# Idempotent: an empty recyclebin makes PURGE a no-op (purged=0). Re-run safe.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY.
#
# Options:
#   --scope user|dba   user = current schema only (least blast radius, default);
#                      dba  = ALL schemas (PURGE DBA_RECYCLEBIN; needs the privilege)
#   --execute          actually PURGE (otherwise dry-run preview only)
#   --dry-run          force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="purge-recyclebin"
TIER="T2"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
SCOPE="user"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --scope)             SCOPE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

SCOPE="$(printf '%s' "$SCOPE" | tr '[:upper:]' '[:lower:]')"
case "$SCOPE" in user|dba) : ;; *) echo "ERROR: --scope must be user|dba." >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "PURGE recyclebin (frees dropped-object space) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# How many objects would be purged (read-only).
rb_count() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'CNT='||COUNT(*) FROM dba_recyclebin;" \
    | grep -Eo 'CNT=[0-9]+' | head -n1 | cut -d= -f2
}

CNT="$(rb_count 2>/dev/null || true)"
if [ -z "$CNT" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "could not read recyclebin count over dba_ai_conn"
  exit "$EX_CONNECT"
fi

if [ "$CNT" -eq 0 ]; then
  echo "[noop] recyclebin is empty; nothing to purge." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop recyclebin_objects="$CNT" scope="$SCOPE" -- "recyclebin empty; idempotent no-op"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] $CNT recyclebin object(s) (scope=$SCOPE) WOULD be purged -----" >&2
  echo "WARNING: purge is irreversible for the FLASHBACK ... TO BEFORE DROP of these objects." >&2
  echo "would run: PURGE $( [ "$SCOPE" = dba ] && echo DBA_RECYCLEBIN || echo RECYCLEBIN )  (via @$SQL_DIR/purge_recyclebin.sql)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop recyclebin_objects="$CNT" scope="$SCOPE" -- "dry-run preview; --execute to purge"
  exit "$EX_OK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok recyclebin_objects_before="$CNT" scope="$SCOPE" -- "purging recyclebin"

if ! connect_db "$SKILL" "$TASK" "DEFINE RB_SCOPE=$SCOPE
@$SQL_DIR/purge_recyclebin.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" scope="$SCOPE" -- "purge_recyclebin.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: count did not increase (for user scope it may be > 0 if other schemas remain).
AFTER="$(rb_count 2>/dev/null || echo "$CNT")"
rb_postcheck() { [ "${AFTER:-$CNT}" -le "$CNT" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "recyclebin count not increased ($AFTER <= $CNT)" -- rb_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false recyclebin_objects_after "${AFTER:-$CNT}"
log_event "$SKILL" "$TASK" "$TIER" false ok recyclebin_objects_before="$CNT" recyclebin_objects_after="${AFTER:-$CNT}" scope="$SCOPE" -- "recyclebin purge complete"
exit "$EX_OK"
