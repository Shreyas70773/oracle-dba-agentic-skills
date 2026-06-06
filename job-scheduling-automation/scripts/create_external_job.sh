#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | create an EXTERNAL (OS executable) DBMS_SCHEDULER job (--dry-run default ; --execute to act)
#
# External / OS script job scheduling (L2). Creates a job_type=EXECUTABLE job that
# runs an OS program under a pre-existing SCHEDULER CREDENTIAL, via the SQLcl saved
# connection dba_ai_conn (wallet). In-DB SQL routes through sql/create_external_job.sql.
#
# SECURITY (critical): an external job runs an OS program as the OS user behind a
# SCHEDULER CREDENTIAL. The credential MUST already exist (created out of band from
# the Oracle Wallet via DBMS_CREDENTIAL) — this wrapper and its SQL NEVER create a
# credential and NEVER embed an OS password. A blank/placeholder credential is
# REJECTED so we never fall back to the deprecated run-as-oracle-owner path.
#
# Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
# IDEMPOTENT: existing owner.name -> no-op (state=exists); never drops/recreates.
# Reversible: DISABLE then DROP_JOB (runbook #job-drop).
#
# Usage:
#   create_external_job.sh --owner OPS --name RUN_ETL \
#       --executable /u01/app/scripts/etl.sh \
#       --credential OS_BATCH_CRED \
#       --interval 'FREQ=DAILY;BYHOUR=3' \
#       [--arguments 'arg1,arg2'] [--job-class DEFAULT_JOB_CLASS] [--enabled TRUE] \
#       [--comments 'nightly ETL'] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="jobs"
TASK="create-external-job"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

JOB_OWNER=""; JOB_NAME=""; EXECUTABLE=""; CREDENTIAL_NAME=""; REPEAT_INTERVAL=""
ARGUMENTS=""; JOB_CLASS="DEFAULT_JOB_CLASS"; ENABLED="TRUE"
COMMENTS="external job created by oracle-dba-job-scheduling-automation"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --owner OWNER --name JOB --executable /path/prog --credential CRED --interval 'CAL' [opts] [--execute]
  --owner OWNER       Schema to own the job (required).
  --name  JOB         Job name (required).
  --executable PATH   Full path to the OS program to run (required).
  --credential CRED   Pre-existing SCHEDULER credential name (required; never created here).
  --interval STR      repeat_interval / calendaring string (required).
  --arguments CSV     Comma-separated positional argv (optional).
  --job-class CLS     Scheduler job class (default $JOB_CLASS).
  --enabled B         TRUE|FALSE enable after create (default $ENABLED).
  --comments STR      Free-text comment.
  --execute           Apply (default is dry-run preview).
  --dry-run           Explicit preview (default).
  --help              Show this help.
T2: dry-run is the DEFAULT. SQLcl saved connection dba_ai_conn; no OS password ever embedded.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)      JOB_OWNER="${2:?value required}"; shift 2 ;;
    --name)       JOB_NAME="${2:?value required}"; shift 2 ;;
    --executable) EXECUTABLE="${2:?value required}"; shift 2 ;;
    --credential) CREDENTIAL_NAME="${2:?value required}"; shift 2 ;;
    --interval)   REPEAT_INTERVAL="${2:?value required}"; shift 2 ;;
    --arguments)  ARGUMENTS="${2:?value required}"; shift 2 ;;
    --job-class)  JOB_CLASS="${2:?value required}"; shift 2 ;;
    --enabled)    ENABLED="${2:?value required}"; shift 2 ;;
    --comments)   COMMENTS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "create EXTERNAL scheduler job (OS credential required) ; --dry-run default ; --execute to act"

_valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$JOB_OWNER" ] || [ -z "$JOB_NAME" ] || [ -z "$EXECUTABLE" ] || [ -z "$CREDENTIAL_NAME" ] || [ -z "$REPEAT_INTERVAL" ]; then
  echo "ERROR: --owner, --name, --executable, --credential and --interval are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! _valid_ident "$JOB_OWNER" || ! _valid_ident "$JOB_NAME" || ! _valid_ident "$JOB_CLASS" || ! _valid_ident "$CREDENTIAL_NAME"; then
  echo "ERROR: --owner/--name/--job-class/--credential must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
# Reject placeholder credential names early (defence-in-depth; SQL also rejects).
case "$(printf '%s' "$CREDENTIAL_NAME" | tr '[:lower:]' '[:upper:]')" in
  NONE|TODO|CHANGE_ME|PLACEHOLDER)
    echo "ERROR: --credential must be a REAL pre-existing scheduler credential (not a placeholder)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "placeholder credential rejected"
    exit "$EX_SECRET" ;;
esac
for v in "$EXECUTABLE" "$ARGUMENTS" "$REPEAT_INTERVAL" "$COMMENTS"; do
  case "$v" in *$'\n'*) echo "ERROR: executable/arguments/interval/comments must be single-line." >&2; exit "$EX_USAGE" ;; esac
done

FULL="$(printf '%s.%s' "$JOB_OWNER" "$JOB_NAME" | tr '[:lower:]' '[:upper:]')"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE_JOB $FULL (EXECUTABLE) -----" >&2
  echo "  executable: $EXECUTABLE" >&2
  echo "  credential: $CREDENTIAL_NAME (must already exist; never created here)" >&2
  echo "  arguments : ${ARGUMENTS:-<none>}" >&2
  echo "  interval  : $REPEAT_INTERVAL  class=$JOB_CLASS enabled=$ENABLED" >&2
  echo "(idempotent: if $FULL already exists, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop job="$FULL" -- "dry-run preview; --execute to create external job"
  exit "$EX_OK"
fi

# Precheck: the named credential exists (read-only probe). Fail closed if not.
cred_exists() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_credentials WHERE credential_name=UPPER('$CREDENTIAL_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "credential $CREDENTIAL_NAME exists" -- cred_exists; then
  echo "ERROR: scheduler credential $CREDENTIAL_NAME not found. Create it out of band (DBMS_CREDENTIAL) from the wallet." >&2
  exit "$EX_PRECHECK"
fi

run_create() {
  connect_db "$SKILL" "$TASK" "DEFINE JOB_OWNER=$JOB_OWNER
DEFINE JOB_NAME=$JOB_NAME
DEFINE EXECUTABLE=$EXECUTABLE
DEFINE ARGUMENTS=$ARGUMENTS
DEFINE CREDENTIAL_NAME=$CREDENTIAL_NAME
DEFINE REPEAT_INTERVAL=$REPEAT_INTERVAL
DEFINE JOB_CLASS=$JOB_CLASS
DEFINE ENABLED=$ENABLED
DEFINE COMMENTS=$COMMENTS
@$SQL_DIR/create_external_job.sql"
}

set +e
OUT="$(run_create)"; rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" job="$FULL" -- "create external job failed"
  exit "$EX_GENERAL"
fi

job_present() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$JOB_OWNER') AND job_name=UPPER('$JOB_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "external job $FULL present" -- job_present; then
  exit "$EX_POSTCHECK"
fi

if printf '%s\n' "$OUT" | grep -q 'job_state=exists'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop job="$FULL" -- "external job already existed; no change (idempotent)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" cred="$CREDENTIAL_NAME" -- "external job created. Rollback: DISABLE then DROP_JOB (see runbooks #job-drop)"
fi
exit "$EX_OK"
