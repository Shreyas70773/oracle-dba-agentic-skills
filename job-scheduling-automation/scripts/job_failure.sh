#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | diagnose=T1 read-only ; remediate=T2 (--dry-run default ; --execute to act)
#
# Job failure troubleshooting (L2). Two subcommands against ONE job, via the SQLcl
# saved connection dba_ai_conn (wallet). In-DB SQL routes through
# sql/job_failure_diagnose.sql (read-only deep dive) and
# sql/job_failure_remediate.sql (clear BROKEN/FAILED state + re-enable).
#
# Subcommands:
#   diagnose  --owner O --name J   (T1, OBSERVE) dump job def, last runs, error stack,
#                                  and job log. Read-only. ALWAYS run this first.
#   remediate --owner O --name J   (T2, REVERSIBLE) after the ROOT CAUSE is fixed,
#                                  re-ENABLE a job that tripped max_failures so the
#                                  scheduler resumes it. Does NOT force a run, change
#                                  the action, or drop anything. --dry-run default.
#
# Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
# IDEMPOTENT: remediate no-ops if already ENABLED/RUNNING and not broken.
# Reversible: DBMS_SCHEDULER.DISABLE to undo a re-enable.
#
# Usage:
#   job_failure.sh diagnose  --owner HR --name LOAD_FACTS
#   job_failure.sh remediate --owner HR --name LOAD_FACTS [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="jobs"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  diagnose|remediate) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected diagnose|remediate)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
JOB_OWNER=""; JOB_NAME=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner) JOB_OWNER="${2:?value required}"; shift 2 ;;
    --name)  JOB_NAME="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

_valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$JOB_OWNER" ] || [ -z "$JOB_NAME" ] || ! _valid_ident "$JOB_OWNER" || ! _valid_ident "$JOB_NAME"; then
  echo "ERROR: --owner and --name (valid identifiers) are required." >&2
  log_event "$SKILL" "job-$SUBCMD" T1 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid owner/name"
  exit "$EX_USAGE"
fi
FULL="$(printf '%s.%s' "$JOB_OWNER" "$JOB_NAME" | tr '[:lower:]' '[:upper:]')"

# ============================ DIAGNOSE (T1) ================================
if [ "$SUBCMD" = "diagnose" ]; then
  TIER="T1"; TASK="job-failure-diagnose"
  print_banner "$TIER" OBSERVE "read-only job-failure deep dive ($FULL)"
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  if ! connect_db "$SKILL" "$TASK" "DEFINE JOB_OWNER=$JOB_OWNER
DEFINE JOB_NAME=$JOB_NAME
@$SQL_DIR/job_failure_diagnose.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" -- "job-failure diagnosis reported"
  exit "$EX_OK"
fi

# ============================ REMEDIATE (T2) ===============================
TIER="T2"; TASK="job-failure-remediate"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "clear BROKEN/FAILED + re-enable job ($FULL) ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would re-ENABLE $FULL (clears BROKEN/FAILED state) -----" >&2
  echo "PREREQUISITE: fix the ROOT CAUSE first (run 'job_failure.sh diagnose ...')." >&2
  echo "(idempotent: if already ENABLED and not broken, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop job="$FULL" -- "dry-run preview; --execute to re-enable after root-cause fix"
  exit "$EX_OK"
fi

# Precheck: job exists.
job_exists() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$JOB_OWNER') AND job_name=UPPER('$JOB_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "job $FULL exists" -- job_exists; then
  exit "$EX_PRECHECK"
fi

set +e
OUT="$(connect_db "$SKILL" "$TASK" "DEFINE JOB_OWNER=$JOB_OWNER
DEFINE JOB_NAME=$JOB_NAME
@$SQL_DIR/job_failure_remediate.sql")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" job="$FULL" -- "remediate failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the SQL reported one of the accepted terminal states.
if ! printf '%s\n' "$OUT" | grep -Eq 'remediate_state=(re_enabled|already_enabled|running_skip)'; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" job="$FULL" -- "remediate postcheck failed"
  exit "$EX_POSTCHECK"
fi

STATE="$(printf '%s\n' "$OUT" | sed -n 's/.*KEYVAL remediate_state=\([^ ]*\).*/\1/p' | tail -1)"
if [ "$STATE" = "re_enabled" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok job="$FULL" -- "job re-enabled; failure state cleared. Rollback: DBMS_SCHEDULER.DISABLE"
else
  log_event "$SKILL" "$TASK" "$TIER" false noop job="$FULL" state="$STATE" -- "no change needed (idempotent)"
fi
exit "$EX_OK"
