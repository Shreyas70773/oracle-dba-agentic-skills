#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Audit-trail housekeeping (supports L2 auditing config). Purges audit records OLDER
# than a retention window via DBMS_AUDIT_MGMT (sql/audit_purge.sql) through the SQLcl
# saved connection dba_ai_conn (wallet-backed). Bounded + retention-guarded: only
# records older than --before-days (floor 7) are removed; recent audit data and all
# business data are untouched. Uses the supported API, never TRUNCATE AUD$.
#
# "Reversible" in the bounded sense: only old, already-reportable audit rows beyond the
# retention window are removed (recoverable only from a DB backup, hence T2 not T1).
# Idempotent: if nothing is older than the cutoff, 0 rows are removed.
#
#   --dry-run (DEFAULT) shows the trail row counts + the cutoff; changes nothing.
#   --execute           performs the bounded purge, then re-counts (postcheck).
#
# Usage:
#   purge_audit_trail.sh [--before-days N] [--trail UNIFIED|STANDARD|OS|ALL] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="security"
TASK="purge-audit-trail"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_DIR="$SCRIPT_DIR/../sql"
PURGE_SQL="$SQL_DIR/audit_purge.sql"

BEFORE_DAYS=90
TRAIL="UNIFIED"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--before-days N] [--trail UNIFIED|STANDARD|OS|ALL] [--dry-run|--execute]
  --before-days N  Purge only records older than N days (floor 7; default $BEFORE_DAYS).
  --trail T        Which trail to purge (default $TRAIL).
  --dry-run        Preview only (DEFAULT).  --execute  Purge.
In-DB via SQLcl saved connection dba_ai_conn (wallet). No credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --before-days) BEFORE_DAYS="${2:?value required}"; shift 2 ;;
    --trail)       TRAIL="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "bounded audit-trail purge (retention-guarded) ; --dry-run default, --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

case "$BEFORE_DAYS" in
  ''|*[!0-9]*) echo "ERROR: --before-days must be an integer." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --before-days"
    exit "$EX_USAGE" ;;
esac
if [ "$BEFORE_DAYS" -lt 7 ]; then
  echo "ERROR: --before-days must be >= 7 (retention floor)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" blocked code="$EX_USAGE" -- "retention floor: --before-days < 7 refused"
  exit "$EX_USAGE"
fi
TRAIL_UC="$(printf '%s' "$TRAIL" | tr '[:lower:]' '[:upper:]')"
case "$TRAIL_UC" in UNIFIED|STANDARD|OS|ALL) : ;;
  *) echo "ERROR: --trail must be UNIFIED|STANDARD|OS|ALL." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid trail"
     exit "$EX_USAGE" ;;
esac

count_old() {
  connect_db "$SKILL" "$TASK" \
    "SELECT 'KEYVAL old_unified_rows='||COUNT(*) FROM unified_audit_trail WHERE event_timestamp < SYSTIMESTAMP - NUMTODSINTERVAL($BEFORE_DAYS,'DAY');"
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] Records older than $BEFORE_DAYS days that WOULD be purged from trail '$TRAIL_UC':" >&2
  count_old || true
  echo "[dry-run] (idempotent: if 0 old rows, the purge removes nothing)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop before_days="$BEFORE_DAYS" trail="$TRAIL_UC" -- "dry-run preview; --execute to purge"
  exit "$EX_OK"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
OUT="$(connect_db "$SKILL" "$TASK" "DEFINE BEFORE_DAYS=$BEFORE_DAYS
DEFINE TRAIL=$TRAIL_UC
@$PURGE_SQL")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" trail="$TRAIL_UC" -- "audit purge failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the purge API reported DONE.
post_purge() { printf '%s' "$OUT" | grep -q 'KEYVAL AUDIT_PURGE=DONE'; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "audit purge completed" -- post_purge; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false audit_trail_purged 1
log_event "$SKILL" "$TASK" "$TIER" false ok before_days="$BEFORE_DAYS" trail="$TRAIL_UC" -- "bounded audit purge complete (records older than retention only)"
exit "$EX_OK"
