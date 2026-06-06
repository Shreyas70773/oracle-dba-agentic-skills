#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only alert-log error monitor (self-executes freely)
#
# Alert log error monitoring (L1). Scans the alert log for ORA-/critical patterns SINCE a
# persisted watermark, so re-runs only report NEW errors (idempotent). Primary mechanism is
# ADRCI (`adrci exec="set home ...; show alert -p ..."`) on the host; it works without SQL.
# Read-only: never edits/purges the alert log or ADR.
#
# Watermark: an ISO timestamp stored under the canonical log dir. First run uses --since
# (default: last 60 min) so the very first scan is bounded, then advances the watermark.
#
# Runs on Oracle 19c and 23ai (ADRCI on both). Host command (cannot go via SQLcl MCP).
#
# Usage:
#   check_alert_log.sh [--adr-home HOME] [--since-mins N] [--pattern REGEX] [--help]
#     --adr-home HOME   ADR home (e.g. diag/rdbms/<db>/<inst>); default: ADRCI single home.
#     --since-mins N    On first run (no watermark) look back N minutes (default 60).
#     --pattern REGEX   Extra grep -E pattern OR'd with the default ORA-/error set.
#
# Exit codes: 0 ok (incl. errors-found finding), 2 usage, 3 precheck (adrci not found).

set -euo pipefail

SKILL="monitoring"
TASK="alert-log-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

ADR_HOME=""
SINCE_MINS=60
EXTRA_PATTERN=""

# Default critical patterns: ANY ORA-/TNS- error, instance termination, corruption, deadlocks.
# NOTE: use 'ORA-[0-9]+' (NOT 'ORA-0+[0-9]+'): Oracle error numbers are not all leading-zero
# (e.g. ORA-19809/ORA-19804 FRA-full, ORA-1578) so a leading-zero-anchored regex silently
# misses them. The specific ORA-006xx/074xx tokens below are kept for readability/intent.
DEFAULT_PATTERN='ORA-[0-9]+|TNS-[0-9]+|ORA-00600|ORA-07445|ORA-04031|ORA-01578|ORA-19809|ORA-19804|Corrupt|deadlock|terminating the instance|PMON failed|Instance terminated'

WATERMARK_DIR="$ODB_LOG_ROOT/$SKILL"
WATERMARK_FILE="$WATERMARK_DIR/alert-log.watermark"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--adr-home HOME] [--since-mins N] [--pattern REGEX] [--help]
  --adr-home HOME  ADR home path (default: the single ADRCI home if only one).
  --since-mins N   First-run lookback window in minutes (default $SINCE_MINS).
  --pattern REGEX  Extra grep -E pattern OR'd with the default ORA-/critical set.
  Read-only (T1). Host-level ADRCI scan; idempotent via a persisted watermark.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adr-home)  ADR_HOME="${2:?value required}"; shift 2 ;;
    --since-mins) SINCE_MINS="${2:?value required}"; shift 2 ;;
    --pattern)   EXTRA_PATTERN="${2:?value required}"; shift 2 ;;
    --help|-h)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$SINCE_MINS" in ''|*[!0-9]*) echo "ERROR: --since-mins must be an integer" >&2; exit "$EX_USAGE" ;; esac

print_banner "$TIER" OBSERVE "read-only alert-log error scan"

if ! command -v adrci >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "adrci not found on PATH (set ORACLE_HOME/bin); cannot scan alert log"
  exit "$EX_PRECHECK"
fi

mkdir -p "$WATERMARK_DIR" 2>/dev/null || true

# Determine the lower time bound: persisted watermark, else now - SINCE_MINS.
if [ -f "$WATERMARK_FILE" ] && [ -s "$WATERMARK_FILE" ]; then
  SINCE_TS="$(tail -1 "$WATERMARK_FILE")"
else
  SINCE_TS="$(date -u -d "-${SINCE_MINS} min" +'%Y-%m-%d %H:%M:%S' 2>/dev/null || date -u +'%Y-%m-%d %H:%M:%S')"
fi
NOW_TS="$(date -u +'%Y-%m-%d %H:%M:%S')"

PATTERN="$DEFAULT_PATTERN"
[ -n "$EXTRA_PATTERN" ] && PATTERN="$PATTERN|$EXTRA_PATTERN"

log_event "$SKILL" "$TASK" "$TIER" false ok since="$SINCE_TS" -- "scanning alert log for ORA-/critical entries since watermark (read-only)"

# Build the ADRCI command. show alert -p filters by message_time; -term emits plain text.
ADR_PRE=""
[ -n "$ADR_HOME" ] && ADR_PRE="set home $ADR_HOME; "
ADR_CMD="${ADR_PRE}show alert -p \"message_time > '$SINCE_TS'\" -term"

set +e
ALERT_OUT="$(adrci exec="$ADR_CMD" 2>&1)"
adr_rc=$?
set -e

if [ "$adr_rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$adr_rc" -- "adrci scan failed (check ADR home / permissions)"
  exit "$EX_GENERAL"
fi

# Count matching critical lines.
MATCHES="$(printf '%s\n' "$ALERT_OUT" | grep -E "$PATTERN" || true)"
match_count="$(printf '%s\n' "$MATCHES" | grep -c . || true)"
[ -z "$match_count" ] && match_count=0

# ORA-00600 / ORA-07445 / corruption are escalation-worthy.
critical_count="$(printf '%s\n' "$MATCHES" | grep -Ec 'ORA-00600|ORA-07445|ORA-01578|Corrupt|terminating the instance|Instance terminated' || true)"
[ -z "$critical_count" ] && critical_count=0

emit_metric "$SKILL" "$TASK" "$TIER" false alert_errors_new "$match_count"
emit_metric "$SKILL" "$TASK" "$TIER" false alert_critical_new "$critical_count"

if [ "$match_count" -gt 0 ]; then
  printf '%s\n' "$MATCHES"
fi

findings=0
if [ "$critical_count" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=alert_critical_errors count="$critical_count" -- "CRITICAL alert-log entries (ORA-00600/07445/corruption/termination); engage Oracle Support and capture incident packages via ADRCI"
  findings=$((findings + 1))
elif [ "$match_count" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=alert_errors count="$match_count" -- "new ORA-/error entries in alert log since last scan; review above"
  findings=$((findings + 1))
fi

# Advance the watermark (idempotent: next run only sees newer entries).
printf '%s\n' "$NOW_TS" > "$WATERMARK_FILE" 2>/dev/null || true

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" watermark="$NOW_TS" -- "alert-log scan WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 watermark="$NOW_TS" -- "alert-log scan complete; no new errors since last watermark"
fi

exit "$EX_OK"
