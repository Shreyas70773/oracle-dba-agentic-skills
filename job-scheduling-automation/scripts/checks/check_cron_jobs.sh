#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only OS cron / scheduled-job inventory + run-outcome scan (self-executes freely)
#
# Cron job monitoring (L1). The OS-side complement to scheduler job monitoring:
# inspects the host job scheduler (cron) and the oracle-dba job output logs to
# surface scheduled-OS-job failures (the .sh wrappers that run RMAN/Data Pump/etc
# under cron). This is HOST work and CANNOT go through SQLcl MCP, so it is a script
# (routing: ../../../references/INTEGRATION-PLAYBOOK.md). It is purely read-only.
#
# What it does (no mutation, ever):
#   1. Enumerates cron sources: the invoking user's crontab, /etc/crontab,
#      /etc/cron.d/* and the oracle-dba drop-in if present. Counts oracle-dba lines.
#   2. Scans the oracle-dba log root (/var/log/oracle-dba) for recent structured
#      log lines with outcome=fail|blocked written by scheduled wrapper runs, within
#      a lookback window, and counts them per skill.
#   3. Emits KEYVAL metrics + threshold findings (non-fatal) for downstream alerting.
#
# Runs on any Linux host with cron. Idempotent by nature (read-only). Safe to
# schedule frequently. Does NOT require a database connection (it watches the
# host scheduler + logs), so it works even when the DB is down.
#
# Usage:
#   check_cron_jobs.sh [--lookback-hours N] [--max-failures N] [--log-root DIR]
#                      [--expect-pattern REGEX] [--help]
#
# Exit codes (see _common conventions): 0 ok, 2 usage. Findings do NOT fail the run.

set -euo pipefail

SKILL="jobs"
TASK="cron-job-monitor-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
# shellcheck source=/dev/null
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

LOOKBACK_HOURS=24
MAX_FAILURES=0
LOG_ROOT="$ODB_LOG_ROOT"          # /var/log/oracle-dba (from lib.sh)
EXPECT_PATTERN=""                  # optional: warn if NO crontab line matches this regex

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--lookback-hours N] [--max-failures N] [--log-root DIR] [--expect-pattern REGEX]
  --lookback-hours N   Scan log lines from the last N hours (default $LOOKBACK_HOURS).
  --max-failures N     Finding if outcome=fail|blocked lines in window exceed N (default $MAX_FAILURES).
  --log-root DIR       oracle-dba structured-log root to scan (default $LOG_ROOT).
  --expect-pattern RE  Finding if NO cron line matches RE (verify an expected job is scheduled).
  --help               Show this help.
Read-only (T1). No DB connection required. No credentials accepted on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --lookback-hours) LOOKBACK_HOURS="${2:?value required}"; shift 2 ;;
    --max-failures)   MAX_FAILURES="${2:?value required}"; shift 2 ;;
    --log-root)       LOG_ROOT="${2:?value required}"; shift 2 ;;
    --expect-pattern) EXPECT_PATTERN="${2:?value required}"; shift 2 ;;
    --help|-h)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$LOOKBACK_HOURS$MAX_FAILURES" in *[!0-9]*)
  echo "ERROR: --lookback-hours and --max-failures must be integers." >&2
  exit "$EX_USAGE" ;;
esac

print_banner "$TIER" OBSERVE "read-only OS cron / scheduled-job status scan"
log_event "$SKILL" "$TASK" "$TIER" false ok lookback_h="$LOOKBACK_HOURS" -- "scanning cron sources + oracle-dba logs (read-only)"

# --- 1. Cron source inventory ------------------------------------------------
echo "=== Cron sources ==="
CRON_LINES=0
ODB_CRON_LINES=0
CRON_TEXT=""

# user crontab (may be empty / not allowed; never fatal)
set +e
USER_CRON="$(crontab -l 2>/dev/null)"
set -e
if [ -n "$USER_CRON" ]; then
  echo "--- user crontab ($(id -un)) ---"
  printf '%s\n' "$USER_CRON" | grep -vE '^\s*#|^\s*$' || true
  CRON_TEXT="$CRON_TEXT
$USER_CRON"
fi

for f in /etc/crontab /etc/cron.d/*; do
  [ -f "$f" ] || continue
  echo "--- $f ---"
  grep -vE '^\s*#|^\s*$' "$f" 2>/dev/null || true
  CRON_TEXT="$CRON_TEXT
$(cat "$f" 2>/dev/null)"
done

# Count active (non-comment) cron lines + oracle-dba lines specifically.
CRON_LINES="$(printf '%s\n' "$CRON_TEXT" | grep -cvE '^\s*#|^\s*$' || true)"
ODB_CRON_LINES="$(printf '%s\n' "$CRON_TEXT" | grep -cE 'oracle-dba' || true)"
[ -z "$CRON_LINES" ] && CRON_LINES=0
[ -z "$ODB_CRON_LINES" ] && ODB_CRON_LINES=0

emit_metric "$SKILL" "$TASK" "$TIER" false cron_active_lines "$CRON_LINES"
emit_metric "$SKILL" "$TASK" "$TIER" false cron_oracle_dba_lines "$ODB_CRON_LINES"

# --- 2. Recent scheduled-run failures in oracle-dba structured logs ----------
echo ""
echo "=== Recent oracle-dba job-run failures (last ${LOOKBACK_HOURS}h, outcome=fail|blocked) ==="
FAIL_COUNT=0
if [ -d "$LOG_ROOT" ]; then
  # Newer than N hours; match structured fail/blocked outcomes. find -mmin avoids
  # date-math portability issues. Print the offending lines for the operator.
  while IFS= read -r logf; do
    [ -f "$logf" ] || continue
    set +e
    matches="$(grep -E 'outcome=(fail|blocked)' "$logf" 2>/dev/null)"
    set -e
    if [ -n "$matches" ]; then
      printf '%s\n' "$matches"
      n="$(printf '%s\n' "$matches" | grep -c . || true)"
      FAIL_COUNT=$((FAIL_COUNT + ${n:-0}))
    fi
  done < <(find "$LOG_ROOT" -type f -name '*.log' -mmin "-$((LOOKBACK_HOURS * 60))" 2>/dev/null)
else
  echo "(log root $LOG_ROOT not present yet; no scheduled runs recorded)"
fi
emit_metric "$SKILL" "$TASK" "$TIER" false scheduled_failures "$FAIL_COUNT"

# --- 3. Expected-job presence check (optional) -------------------------------
EXPECT_MISSING=0
if [ -n "$EXPECT_PATTERN" ]; then
  if printf '%s\n' "$CRON_TEXT" | grep -Eq "$EXPECT_PATTERN"; then
    echo "expected cron pattern present: $EXPECT_PATTERN"
  else
    EXPECT_MISSING=1
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=expected_job_missing pattern="$EXPECT_PATTERN" -- "no cron line matched the expected pattern"
  fi
fi

# --- Findings ----------------------------------------------------------------
findings=0
if [ "$FAIL_COUNT" -gt "$MAX_FAILURES" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=scheduled_failures count="$FAIL_COUNT" threshold="$MAX_FAILURES" -- "scheduled job-run failures exceed threshold"
  findings=$((findings + 1))
fi
[ "$EXPECT_MISSING" -eq 1 ] && findings=$((findings + 1))

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "cron job scan complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "cron job scan complete; no threshold findings"
fi

exit "$EX_OK"
