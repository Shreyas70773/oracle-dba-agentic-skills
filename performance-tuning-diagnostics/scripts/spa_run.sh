#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | run a SQL Performance Analyzer (SPA) trial+compare ; --dry-run default ; --execute to act
#
# SQL Performance Analyzer driver for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. THIS WRAPPER is the only sanctioned entry point — never @ sql/spa_run.sql
# directly (that bypasses the licensing/EXPLAIN gates below).
#
# LICENSING: SPA + SQL Tuning Sets require the Real Application Testing / Tuning Pack.
# This wrapper REFUSES to run without --confirm-licensed (operator attests the site is
# licensed). Logs the attestation; never bypasses it.
#
# SAFETY: --method defaults to EXPLAIN (no SQL execution — pure plan analysis). The
# workload-changing TEST EXECUTE variant ACTUALLY RUNS the tuning-set SQL against the
# connected database and is REFUSED unless BOTH --method "TEST EXECUTE" AND the extra
# explicit --allow-test-execute flag are supplied. Run TEST EXECUTE only on a TEST
# system (see references/runbooks.md). Gated at T2: --dry-run default; --execute to act.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   spa_run.sh --task <T> --sts <STS> --trial <TRIAL> --confirm-licensed [--method EXPLAIN] [--compare-to <TRIAL>] [--execute]
#   spa_run.sh --task <T> --sts <STS> --trial <TRIAL> --confirm-licensed --method "TEST EXECUTE" --allow-test-execute --execute
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="spa-run"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/spa_run.sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
SPA_TASK=""
STS=""
TRIAL=""
METHOD="EXPLAIN"
COMPARE_TO=""
CONFIRM_LICENSED="no"
ALLOW_TEST_EXECUTE="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --task)       SPA_TASK="${2:?value required}"; shift 2 ;;
    --sts)        STS="${2:?value required}"; shift 2 ;;
    --trial)      TRIAL="${2:?value required}"; shift 2 ;;
    --method)     METHOD="${2:?value required}"; shift 2 ;;
    --compare-to) COMPARE_TO="${2:?value required}"; shift 2 ;;
    --confirm-licensed)   CONFIRM_LICENSED="yes"; shift ;;
    --allow-test-execute) ALLOW_TEST_EXECUTE="yes"; shift ;;
    --execute|--dry-run)  shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

METHOD="$(printf '%s' "$METHOD" | tr '[:lower:]' '[:upper:]')"
print_banner "$TIER" "REVERSIBLE" "SPA task=$SPA_TASK sts=$STS trial=$TRIAL method=$METHOD ; --dry-run default ; --execute to act"

# Required identifiers (loose object-name validation; no injection).
name_ok() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_$#]{1,128}$'; }
for pair in "task:$SPA_TASK" "sts:$STS" "trial:$TRIAL"; do
  k="${pair%%:*}"; v="${pair#*:}"
  if [ -z "$v" ] || ! name_ok "$v"; then
    echo "ERROR: --$k is required and must be a valid object name." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid --$k"; exit "$EX_USAGE"
  fi
done
if [ -n "$COMPARE_TO" ] && ! name_ok "$COMPARE_TO"; then
  echo "ERROR: --compare-to must be a valid trial name." >&2; exit "$EX_USAGE"
fi

# Licensing gate.
if [ "$CONFIRM_LICENSED" != "yes" ]; then
  echo "ERROR: SPA requires the Real Application Testing / Tuning Pack license." >&2
  echo "       Re-run with --confirm-licensed to attest your site is licensed." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" blocked code="$EX_USAGE" -- "refused: --confirm-licensed not supplied"
  exit "$EX_USAGE"
fi

# Method gate: default EXPLAIN; TEST EXECUTE needs the extra explicit flag.
case "$METHOD" in
  EXPLAIN) : ;;
  "TEST EXECUTE")
    if [ "$ALLOW_TEST_EXECUTE" != "yes" ]; then
      echo "ERROR: --method 'TEST EXECUTE' ACTUALLY RUNS the tuning-set SQL against the" >&2
      echo "       connected database. It is REFUSED unless you also pass --allow-test-execute" >&2
      echo "       AND --execute, and should only run against a TEST system (see runbook)." >&2
      log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" blocked code="$EX_USAGE" -- "refused TEST EXECUTE without --allow-test-execute"
      exit "$EX_USAGE"
    fi ;;
  *) echo "ERROR: --method must be EXPLAIN or 'TEST EXECUTE'." >&2
     log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid method"; exit "$EX_USAGE" ;;
esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" ok licensed=attested method="$METHOD" -- "operator attested RAT/Tuning Pack license"

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] WOULD create/reuse SPA task '$SPA_TASK' over STS '$STS' and run trial '$TRIAL' (method=$METHOD)." >&2
  [ -n "$COMPARE_TO" ] && echo "[dry-run] WOULD also COMPARE '$COMPARE_TO' vs '$TRIAL' on elapsed_time." >&2
  if [ "$METHOD" = "TEST EXECUTE" ]; then
    echo "[dry-run] WARNING: TEST EXECUTE runs the SQL workload — only do this on a TEST system." >&2
  fi
  echo "[dry-run] re-run with --execute to act." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop spa_task="$SPA_TASK" method="$METHOD" -- "dry-run preview; --execute to run SPA"
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok spa_task="$SPA_TASK" sts="$STS" trial="$TRIAL" method="$METHOD" -- "running SPA trial"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE SPA_TASK=$SPA_TASK
DEFINE SPA_STS=$STS
DEFINE SPA_TRIAL=$TRIAL
DEFINE SPA_METHOD=$METHOD
DEFINE SPA_COMPARE_TO=${COMPARE_TO:-~NONE~}
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" spa_task="$SPA_TASK" -- "spa_run.sql failed"
  exit "$rc"
fi

# Postcheck: the trial now exists in DBA_ADVISOR_EXECUTIONS for this task.
spa_postcheck() {
  connect_db "$SKILL" "$TASK" "SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT CASE WHEN COUNT(*) > 0 THEN 'PRESENT' ELSE 'ABSENT' END
FROM dba_advisor_executions
WHERE task_name='$SPA_TASK' AND execution_name='$TRIAL';" | grep -qi 'PRESENT'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "SPA trial $TRIAL recorded in DBA_ADVISOR_EXECUTIONS" -- spa_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok spa_task="$SPA_TASK" trial="$TRIAL" method="$METHOD" -- "SPA trial complete; report produced"
exit "$EX_OK"
