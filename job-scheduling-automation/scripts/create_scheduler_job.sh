#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | create a PL/SQL-block DBMS_SCHEDULER job (--dry-run default ; --execute to act)
#
# DBMS_SCHEDULER job creation (L2). Creates an in-DB PL/SQL-block job (job_type=
# PLSQL_BLOCK) via the SQLcl saved connection dba_ai_conn (wallet). In-DB SQL routes
# through sql/create_scheduler_job.sql (routing: ../../references/INTEGRATION-PLAYBOOK.md).
#
# Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
# IDEMPOTENT: if owner.name already exists the SQL no-ops (state=exists); it NEVER
# drops/recreates an existing job (drop is the T3 runbook #job-drop). The job runs
# as the connected schema user — no OS credential, no embedded password.
# Reversible: DISABLE then DROP_JOB (runbook) to remove a freshly created job.
#
# Usage:
#   create_scheduler_job.sh --owner HR --name PURGE_STALE \
#       --action 'BEGIN hr.purge_pkg.run; END;' \
#       --interval 'FREQ=DAILY;BYHOUR=2' \
#       [--job-class DEFAULT_JOB_CLASS] [--auto-drop FALSE] [--enabled TRUE] \
#       [--comments 'nightly purge'] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="jobs"
TASK="create-scheduler-job"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

JOB_OWNER=""; JOB_NAME=""; JOB_ACTION=""; REPEAT_INTERVAL=""
JOB_CLASS="DEFAULT_JOB_CLASS"; AUTO_DROP="FALSE"; ENABLED="TRUE"; COMMENTS="created by oracle-dba-job-scheduling-automation"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --owner OWNER --name JOB --action 'PLSQL_BLOCK' --interval 'CALENDAR' [opts] [--execute]
  --owner OWNER     Schema to own the job (required).
  --name  JOB       Job name (required).
  --action 'BLK'    PL/SQL block or proc call, e.g. 'BEGIN my_pkg.run; END;' (required).
  --interval STR    repeat_interval / calendaring string (required), e.g. 'FREQ=DAILY;BYHOUR=2'.
  --job-class CLS   Scheduler job class (default $JOB_CLASS).
  --auto-drop B     TRUE|FALSE auto-drop on completion of a one-off (default $AUTO_DROP).
  --enabled B       TRUE|FALSE enable after create (default $ENABLED).
  --comments STR    Free-text comment.
  --execute         Apply (default is dry-run preview).
  --dry-run         Explicit preview (default).
  --help            Show this help.
T2: dry-run is the DEFAULT. SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)     JOB_OWNER="${2:?value required}"; shift 2 ;;
    --name)      JOB_NAME="${2:?value required}"; shift 2 ;;
    --action)    JOB_ACTION="${2:?value required}"; shift 2 ;;
    --interval)  REPEAT_INTERVAL="${2:?value required}"; shift 2 ;;
    --job-class) JOB_CLASS="${2:?value required}"; shift 2 ;;
    --auto-drop) AUTO_DROP="${2:?value required}"; shift 2 ;;
    --enabled)   ENABLED="${2:?value required}"; shift 2 ;;
    --comments)  COMMENTS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "create PL/SQL scheduler job ; --dry-run default ; --execute to act"

_valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$JOB_OWNER" ] || [ -z "$JOB_NAME" ] || [ -z "$JOB_ACTION" ] || [ -z "$REPEAT_INTERVAL" ]; then
  echo "ERROR: --owner, --name, --action and --interval are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! _valid_ident "$JOB_OWNER" || ! _valid_ident "$JOB_NAME" || ! _valid_ident "$JOB_CLASS"; then
  echo "ERROR: --owner/--name/--job-class must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
case "$AUTO_DROP" in TRUE|FALSE|true|false) : ;; *) echo "ERROR: --auto-drop must be TRUE|FALSE." >&2; exit "$EX_USAGE" ;; esac
case "$ENABLED"   in TRUE|FALSE|true|false) : ;; *) echo "ERROR: --enabled must be TRUE|FALSE." >&2;   exit "$EX_USAGE" ;; esac
# Guard DEFINE-injection through free-text fields (the SQL binds these as DEFINEs).
for v in "$JOB_ACTION" "$REPEAT_INTERVAL" "$COMMENTS"; do
  case "$v" in *$'\n'*) echo "ERROR: action/interval/comments must be single-line." >&2; exit "$EX_USAGE" ;; esac
done

FULL="$(printf '%s.%s' "$JOB_OWNER" "$JOB_NAME" | tr '[:lower:]' '[:upper:]')"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE_JOB $FULL (PLSQL_BLOCK) -----" >&2
  echo "  action  : $JOB_ACTION" >&2
  echo "  interval: $REPEAT_INTERVAL" >&2
  echo "  class=$JOB_CLASS auto_drop=$AUTO_DROP enabled=$ENABLED" >&2
  echo "(idempotent: if $FULL already exists, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop job="$FULL" -- "dry-run preview; --execute to create job"
  exit "$EX_OK"
fi

# Precheck: owner schema exists (read-only probe).
owner_exists() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_users WHERE username=UPPER('$JOB_OWNER');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "owner schema $JOB_OWNER exists" -- owner_exists; then
  exit "$EX_PRECHECK"
fi

run_create() {
  connect_db "$SKILL" "$TASK" "DEFINE JOB_OWNER=$JOB_OWNER
DEFINE JOB_NAME=$JOB_NAME
DEFINE JOB_ACTION=$JOB_ACTION
DEFINE REPEAT_INTERVAL=$REPEAT_INTERVAL
DEFINE JOB_CLASS=$JOB_CLASS
DEFINE AUTO_DROP=$AUTO_DROP
DEFINE ENABLED=$ENABLED
DEFINE COMMENTS=$COMMENTS
@$SQL_DIR/create_scheduler_job.sql"
}

set +e
OUT="$(run_create)"; rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" job="$FULL" -- "create job failed"
  exit "$EX_GENERAL"
fi

# Postcheck: job now present (created or already existed -> both acceptable).
job_present() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$JOB_OWNER') AND job_name=UPPER('$JOB_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "job $FULL present" -- job_present; then
  exit "$EX_POSTCHECK"
fi

if printf '%s\n' "$OUT" | grep -q 'job_state=exists'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop job="$FULL" -- "job already existed; no change (idempotent)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" -- "scheduler job created. Rollback: DISABLE then DROP_JOB (see runbooks #job-drop)"
fi
exit "$EX_OK"
