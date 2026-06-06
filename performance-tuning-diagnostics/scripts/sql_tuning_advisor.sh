#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | run SQL Tuning Advisor for a sql_id ; --dry-run default ; --execute to act
#
# SQL Tuning Advisor execution & review driver for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. (Tuning Pack license required.)
#
# Subcommands:
#   review                  (T1, OBSERVE) print existing advisor tasks/findings.
#                           Read-only; runs immediately. -> sql/sql_tuning_advisor_review.sql
#   run --sql-id <ID>       (T2, REVERSIBLE) create + execute a tuning task for ONE
#                           sql_id and print its RECOMMENDATIONS. Applies NOTHING.
#                           Idempotent (re-run drops/re-creates STA_<ID>). --dry-run default.
#
# Why run is only T2: the advisor produces recommendations (SQL profile / index /
# stats / baseline) but this script never APPLIES them. Applying a profile or
# creating an index is structural/plan-changing = TIER 3:
#   references/runbooks.md#sql-tuning-advisor  (approval-token gated, human-driven).
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   sql_tuning_advisor.sh review
#   sql_tuning_advisor.sh run --sql-id 7x9abcd1234ef [--time-limit 1800] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="performance-tuning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#sql-tuning-advisor"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  review|run) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected review|run)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
SQL_ID=""
TIME_LIMIT="1800"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --sql-id)     SQL_ID="${2:?value required}"; shift 2 ;;
    --time-limit) TIME_LIMIT="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ============================ REVIEW (T1) ==================================
if [ "$SUBCMD" = "review" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "review SQL Tuning Advisor tasks/findings (read-only)"
  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "sta-review" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
    exit "$EX_CONNECT"
  fi
  if ! connect_db "$SKILL" "sta-review" "@$SQL_DIR/sql_tuning_advisor_review.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "sta-review" "$TIER" false ok -- "advisor review reported"
  exit "$EX_OK"
fi

# ============================ RUN (T2) =====================================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

# Validate the sql_id (13-char base32-ish token). Prevents injection via the name.
if [ -z "$SQL_ID" ]; then
  echo "ERROR: --sql-id is required for 'run'." >&2
  log_event "$SKILL" "sta-run" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --sql-id"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$SQL_ID" | grep -Eq '^[0-9a-z]{13}$'; then
  echo "ERROR: --sql-id '$SQL_ID' is not a valid 13-char sql_id." >&2
  log_event "$SKILL" "sta-run" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid sql_id"
  exit "$EX_USAGE"
fi
case "$TIME_LIMIT" in ''|*[!0-9]*) echo "ERROR: --time-limit must be an integer (seconds)." >&2
  log_event "$SKILL" "sta-run" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid time-limit"; exit "$EX_USAGE" ;; esac

print_banner "$TIER" "REVERSIBLE" "run SQL Tuning Advisor for $SQL_ID (recommendations only) ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE + EXECUTE tuning task STA_$SQL_ID (scope=COMPREHENSIVE, time_limit=${TIME_LIMIT}s) -----" >&2
  echo "(idempotent: an existing STA_$SQL_ID task is dropped and re-created on a real run)" >&2
  echo "(this PRODUCES RECOMMENDATIONS ONLY — it applies no profile/index/stat; applying = T3 runbook)" >&2
  log_event "$SKILL" "sta-run" "$TIER" true noop sql_id="$SQL_ID" -- "dry-run preview; --execute to run advisor"
  exit "$EX_OK"
fi

# Precheck: instance reachable via dba_ai_conn (read-only probe).
if ! precheck "$SKILL" "sta-run" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "sta-run" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "sta-run" "$TIER" false ok sql_id="$SQL_ID" time_limit="$TIME_LIMIT" -- "running SQL Tuning Advisor (analysis only)"

set +e
REPORT="$(connect_db "$SKILL" "sta-run" "DEFINE SQL_ID=$SQL_ID
DEFINE TIME_LIMIT=$TIME_LIMIT
@$SQL_DIR/sql_tuning_advisor_run.sql")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "sta-run" "$TIER" false fail code="$rc" sql_id="$SQL_ID" -- "advisor task failed"
  exit "$rc"
fi

# Postcheck: a COMPLETED advisor task named STA_<sql_id> now exists.
sta_postcheck() {
  connect_db "$SKILL" "sta-run" \
    "SELECT status FROM dba_advisor_tasks WHERE task_name='STA_$SQL_ID' AND advisor_name='SQL Tuning Advisor';" \
    | grep -qi 'COMPLETED'
}
if ! postcheck "$SKILL" "sta-run" "$TIER" "advisor task STA_$SQL_ID COMPLETED" -- sta_postcheck; then
  exit "$EX_POSTCHECK"
fi

# Surface whether a SQL profile was recommended (a human applies it via the T3 runbook).
if printf '%s\n' "$REPORT" | grep -qi 'SQL PROFILE'; then
  log_event "$SKILL" "sta-run" "$TIER" false ok sql_id="$SQL_ID" finding=profile_recommended -- "advisor recommends a SQL profile; apply via runbook ($RUNBOOK)"
fi

log_event "$SKILL" "sta-run" "$TIER" false ok sql_id="$SQL_ID" -- "advisor task complete; recommendations reported; nothing applied"
exit "$EX_OK"
