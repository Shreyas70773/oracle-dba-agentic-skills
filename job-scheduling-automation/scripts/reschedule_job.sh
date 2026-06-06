#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | change a DBMS_SCHEDULER job's repeat_interval (--dry-run default ; --execute to act)
#
# Job rescheduling (L1 task; mutating -> handled at T2 with dry-run default).
# Changes the repeat_interval (calendaring string) of an existing DBMS_SCHEDULER
# job via the SQLcl saved connection dba_ai_conn (wallet). In-DB SQL routes through
# sql/reschedule_job.sql (routing: ../../references/INTEGRATION-PLAYBOOK.md). Reversible:
# re-run with the previous interval (the script logs the OLD interval first so it
# can be reverted).
#
# Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
# IDEMPOTENT: if repeat_interval already equals --interval, the SQL no-ops
# (state=already_set). Never drops or recreates the job.
#
# Usage:
#   reschedule_job.sh --owner HR --name LOAD_FACTS --interval 'FREQ=DAILY;BYHOUR=2' [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="jobs"
TASK="reschedule-job"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

JOB_OWNER=""
JOB_NAME=""
NEW_INTERVAL=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --owner OWNER --name JOB --interval 'CALENDAR_STRING' [--execute|--dry-run]
  --owner OWNER     Schema owning the job (required).
  --name  JOB       Job name (required).
  --interval STR    New repeat_interval / calendaring string, e.g. 'FREQ=DAILY;BYHOUR=2' (required).
  --execute         Apply the change (default is dry-run preview, changes nothing).
  --dry-run         Explicit preview (default).
  --help            Show this help.
T2: dry-run is the DEFAULT. Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)    JOB_OWNER="${2:?value required}"; shift 2 ;;
    --name)     JOB_NAME="${2:?value required}"; shift 2 ;;
    --interval) NEW_INTERVAL="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "reschedule job repeat_interval ; --dry-run default ; --execute to act"

# Validate identifiers (no injection through owner/name). Interval is passed as a
# DEFINE value to the SQL which binds it via SET_ATTRIBUTE; reject quotes/newlines.
_valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$JOB_OWNER" ] || [ -z "$JOB_NAME" ] || [ -z "$NEW_INTERVAL" ]; then
  echo "ERROR: --owner, --name and --interval are all required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! _valid_ident "$JOB_OWNER" || ! _valid_ident "$JOB_NAME"; then
  echo "ERROR: --owner/--name must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid owner/name identifier"
  exit "$EX_USAGE"
fi
case "$NEW_INTERVAL" in
  *"'"*|*'"'*|*';@'*|*$'\n'*)
    echo "ERROR: --interval contains illegal characters (quotes/newline)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid interval string"
    exit "$EX_USAGE" ;;
esac

FULL="$(printf '%s.%s' "$JOB_OWNER" "$JOB_NAME" | tr '[:lower:]' '[:upper:]')"

run_reschedule() {
  # Build the DEFINE prelude + @script as a single SQL payload through connect_db
  # (the sanctioned, redacting, secret-guarded helper). One DEFINE per line.
  connect_db "$SKILL" "$TASK" "DEFINE JOB_OWNER=$JOB_OWNER
DEFINE JOB_NAME=$JOB_NAME
DEFINE NEW_INTERVAL=$NEW_INTERVAL
@$SQL_DIR/reschedule_job.sql"
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would set repeat_interval of $FULL to: $NEW_INTERVAL -----" >&2
  echo "(idempotent: if it already equals that value, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop job="$FULL" -- "dry-run preview; --execute to reschedule"
  exit "$EX_OK"
fi

# Precheck: job exists (read-only probe through dba_ai_conn).
job_exists() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$JOB_OWNER') AND job_name=UPPER('$JOB_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "job $FULL exists" -- job_exists; then
  exit "$EX_PRECHECK"
fi

# The SQL emits 'KEYVAL old_interval=...' BEFORE changing — capture for rollback.
set +e
OUT="$(run_reschedule)"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" job="$FULL" -- "reschedule failed"
  exit "$EX_GENERAL"
fi

OLD_INTERVAL="$(printf '%s\n' "$OUT" | sed -n 's/.*KEYVAL old_interval=\(.*\)$/\1/p' | tail -1)"
[ -n "$OLD_INTERVAL" ] && log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" rollback_interval="$OLD_INTERVAL" -- "OLD repeat_interval recorded for rollback"

# Postcheck: the SQL reported success (changed or already_set both acceptable).
if ! printf '%s\n' "$OUT" | grep -Eq 'reschedule_state=(changed|already_set)'; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" job="$FULL" -- "reschedule postcheck failed"
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" -- "repeat_interval ensured; next_run_date recomputed. Rollback: re-run with the OLD interval"
exit "$EX_OK"
