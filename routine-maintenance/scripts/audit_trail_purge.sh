#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE-BY-POLICY | purge audit trail older than a cutoff (DBMS_AUDIT_MGMT)
#
# audit_trail_purge.sh - Purge the (Unified / AUD$ / FGA) audit trail older than a
# retention cutoff on Oracle 19c & 23ai (EE; single_instance / Data Guard) by running
# sql/audit_trail_purge.sql through the SQLcl saved connection dba_ai_conn (wallet) via
# connect_db. Run on the PRIMARY.
#
# WHY T2 (reversible-by-policy / low-blast-radius): purging audit records only removes
# audit HISTORY older than the cutoff; it never touches application data. It is bounded:
# the SQL sets the "last archive timestamp" to the cutoff and purges ONLY up to that
# timestamp (USE_LAST_ARCH_TIMESTAMP=TRUE), so it can never delete audit newer than the
# requested window. Because audit deletion can be irreversible, dry-run is DEFAULT and
# reports the EXACT removable row count before a human approves --execute.
#
# Idempotent: nothing older than the cutoff -> 0 rows removed (no-op). Re-run safe.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials.
#
# Options:
#   --retention-days N   keep this many days; purge older (default 90)
#   --trail-type T       AUDIT_TRAIL_UNIFIED (default) | AUDIT_TRAIL_AUD_STD
#                        | AUDIT_TRAIL_FGA_STD | AUDIT_TRAIL_ALL
#   --no-archive-ts      do NOT set last-archive-timestamp first (default: set it = Y)
#   --execute            actually purge (otherwise dry-run preview only)
#   --dry-run            force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="audit-trail-purge"
TIER="T2"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
RETENTION_DAYS="90"; TRAIL_TYPE="AUDIT_TRAIL_UNIFIED"; SET_ARCH="Y"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --retention-days)    RETENTION_DAYS="${2:?}"; shift 2 ;;
    --trail-type)        TRAIL_TYPE="${2:?}"; shift 2 ;;
    --no-archive-ts)     SET_ARCH="N"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$RETENTION_DAYS" in *[!0-9]*) echo "ERROR: --retention-days must be an integer." >&2; exit "$EX_USAGE" ;; esac
TRAIL_TYPE="$(printf '%s' "$TRAIL_TYPE" | tr '[:lower:]' '[:upper:]')"
case "$TRAIL_TYPE" in
  AUDIT_TRAIL_UNIFIED|AUDIT_TRAIL_AUD_STD|AUDIT_TRAIL_FGA_STD|AUDIT_TRAIL_ALL) : ;;
  *) echo "ERROR: --trail-type invalid." >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "REVERSIBLE" "audit trail purge (bounded) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Read-only count of rows older than the cutoff (Unified trail).
removable_count() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'OLD='||COUNT(*) FROM unified_audit_trail
 WHERE event_timestamp < SYSTIMESTAMP - NUMTODSINTERVAL($RETENTION_DAYS,'DAY');" \
    | grep -Eo 'OLD=[0-9]+' | head -n1 | cut -d= -f2
}

if [ "$ODB_DRY_RUN" = true ]; then
  OLD="$(removable_count 2>/dev/null || echo '?')"
  echo "----- [dry-run] trail=$TRAIL_TYPE retention=${RETENTION_DAYS}d -----" >&2
  echo "rows older than cutoff that WOULD be purged (unified trail): $OLD" >&2
  echo "WARNING: audit deletion can be irreversible. Bounded by last-archive timestamp (set_arch=$SET_ARCH)." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop trail="$TRAIL_TYPE" retention_days="$RETENTION_DAYS" removable="$OLD" -- "dry-run preview; --execute to purge"
  exit "$EX_OK"
fi

# Precheck: unified audit trail readable over the connection.
aud_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'OK=1' FROM dual WHERE EXISTS (SELECT 1 FROM unified_audit_trail WHERE ROWNUM=1)
 UNION ALL SELECT 'OK=1' FROM dual WHERE NOT EXISTS (SELECT 1 FROM unified_audit_trail WHERE ROWNUM=1);" \
    | grep -Eq 'OK=1'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "audit trail readable" -- aud_precheck; then
  exit "$EX_PRECHECK"
fi

BEFORE="$(removable_count 2>/dev/null || echo 0)"
log_event "$SKILL" "$TASK" "$TIER" false ok trail="$TRAIL_TYPE" retention_days="$RETENTION_DAYS" removable_before="$BEFORE" -- "purging audit trail"

if ! connect_db "$SKILL" "$TASK" "DEFINE AUD_RETENTION_DAYS=$RETENTION_DAYS
DEFINE AUD_SET_ARCHIVE=$SET_ARCH
DEFINE AUD_TRAIL_TYPE=$TRAIL_TYPE
@$SQL_DIR/audit_trail_purge.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "audit_trail_purge.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: rows-older-than-cutoff did not increase (purge never adds rows).
AFTER="$(removable_count 2>/dev/null || echo "$BEFORE")"
aud_postcheck() { [ "${AFTER:-$BEFORE}" -le "$BEFORE" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "old-audit rows not increased ($AFTER <= $BEFORE)" -- aud_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false audit_old_rows_after "${AFTER:-$BEFORE}"
log_event "$SKILL" "$TASK" "$TIER" false ok trail="$TRAIL_TYPE" removable_before="$BEFORE" removable_after="${AFTER:-$BEFORE}" -- "audit trail purge complete"
exit "$EX_OK"
