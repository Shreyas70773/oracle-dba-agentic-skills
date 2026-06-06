#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | ADR trace/log purge ; requires --dry-run preview (default) ; --execute to act
#
# purge_trace_logs.sh - Purge old diagnostic TRACE / incident / alert-log files from
# the Automatic Diagnostic Repository (ADR) using the SUPPORTED 'adrci' utility
# (PURGE ... -age <minutes>). This is a HOST/OS operation (file cleanup under
# diag/...) so it CANNOT go through SQLcl MCP (restrict level 4 = no host commands);
# it runs as a generated script and is a candidate to later front the custom guarded
# "oracle-dba-ops" MCP server. Sources oracle-dba-common helpers (lib.sh).
#
# WHY T2 (reversible / low-blast-radius): adrci PURGE only removes diagnostic files
# OLDER than the retention age; it never touches the database or current incidents.
# "Reversible" in the operational sense = bounded + previewable: --dry-run shows the
# ADR homes and the SHORTP/LONGP retention and what an age-based purge would target,
# changing nothing. adrci itself has no DELETE-FORCE foot-gun for live data.
#
# Idempotent: if nothing exceeds the retention age, PURGE removes nothing -> noop.
# Re-running is always safe.
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_ADRCI_BIN        adrci binary (default 'adrci' on PATH)
#   ODB_TRACE_AGE_DAYS   purge TRACE/CDUMP older than N days   (default 30)
#   ODB_ALERT_AGE_DAYS   purge ALERT/INCIDENT older than N days(default 90)
#   ODB_ADR_HOME         optional: restrict to a single ADR home path (default: all homes)
#
# Usage:
#   purge_trace_logs.sh [--trace-age-days N] [--alert-age-days N] [--adr-home PATH]
#                       [--execute] [--dry-run] [--help]
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect(adrci missing), 5 dry-run guard,
#             7 postcheck, 8 secret. (see _common conventions.md)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="purge-trace-logs"
TIER="T2"

ODB_ADRCI_BIN="${ODB_ADRCI_BIN:-adrci}"
TRACE_AGE_DAYS="${ODB_TRACE_AGE_DAYS:-30}"
ALERT_AGE_DAYS="${ODB_ALERT_AGE_DAYS:-90}"
ADR_HOME="${ODB_ADR_HOME:-}"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--trace-age-days N] [--alert-age-days N] [--adr-home PATH] [--execute] [--dry-run]
  --trace-age-days N   purge TRACE + CDUMP older than N days (default $TRACE_AGE_DAYS)
  --alert-age-days N   purge ALERT + INCIDENT older than N days (default $ALERT_AGE_DAYS)
  --adr-home PATH      restrict to one ADR home (default: every home adrci sees)
  --execute            actually PURGE (default: preview only)
  --dry-run            force preview mode (default)
SAFETY: age-bounded adrci PURGE only; never touches the database or current incidents.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit "$EX_OK" ;;
    --trace-age-days) TRACE_AGE_DAYS="${2:?}"; shift 2 ;;
    --alert-age-days) ALERT_AGE_DAYS="${2:?}"; shift 2 ;;
    --adr-home) ADR_HOME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;     # consumed by require_dry_run below
    *) echo "ERROR: unknown arg '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$TRACE_AGE_DAYS$ALERT_AGE_DAYS" in
  *[!0-9]*) echo "ERROR: ages must be integers (days)." >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "REVERSIBLE" "adrci age-based trace/log purge ; --dry-run default, --execute to act"
require_dry_run "--dry-run" "$@"   # re-evaluate flags (default dry-run)

# Guard: an --adr-home that smells like a credential is refused.
if ! _odb_assert_no_plaintext_secret "$ADR_HOME"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in --adr-home"
  exit "$EX_SECRET"
fi

if ! command -v "$ODB_ADRCI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "adrci binary '$ODB_ADRCI_BIN' not found"
  exit "$EX_CONNECT"
fi

TRACE_AGE_MIN=$(( TRACE_AGE_DAYS * 1440 ))
ALERT_AGE_MIN=$(( ALERT_AGE_DAYS * 1440 ))

# Build the adrci home selector. Empty => operate on all homes adrci discovers.
adrci_script() {
  # $1 = body of adrci commands (one per line)
  local body="$1"
  if [ -n "$ADR_HOME" ]; then
    printf 'SET HOMEPATH %s\n%s\n' "$ADR_HOME" "$body"
  else
    printf 'SET HOME *\n%s\n' "$body"   # iterate all homes
  fi
}

run_adrci() {
  # $1 = adrci command body. Returns adrci output (redacted).
  local body; body="$(adrci_script "$1")"
  set +e
  printf '%s\n' "$body" | "$ODB_ADRCI_BIN" exec="" 2>&1 | _odb_redact
  local rc=${PIPESTATUS[1]}
  set -e
  return "$rc"
}

PURGE_BODY="$(cat <<EOF
PURGE -age $TRACE_AGE_MIN -type TRACE;
PURGE -age $TRACE_AGE_MIN -type CDUMP;
PURGE -age $ALERT_AGE_MIN -type ALERT;
PURGE -age $ALERT_AGE_MIN -type INCIDENT;
EOF
)"

main() {
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok trace_age_days="$TRACE_AGE_DAYS" alert_age_days="$ALERT_AGE_DAYS" home="${ADR_HOME:-ALL}" -- "computed ADR purge plan"

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] ADR homes in scope (adrci SHOW HOMES):" >&2
    run_adrci "SHOW HOMES;" || true
    echo "[dry-run] retention policy (adrci SHOW CONTROL):" >&2
    run_adrci "SHOW CONTROL;" || true
    echo "[dry-run] would run (age in minutes), changing NOTHING:" >&2
    printf '%s\n' "$PURGE_BODY" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed ADR homes/policy + intended PURGE; changed nothing"
    exit "$EX_OK"
  fi

  # precheck: at least one ADR home is visible to adrci before we purge.
  homes_present() { run_adrci "SHOW HOMES;" | grep -qiE 'diag|ADR Home' ; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "ADR home(s) visible to adrci" -- homes_present; then
    exit "$EX_PRECHECK"
  fi

  echo "[execute] purging ADR diagnostics older than retention..." >&2
  if ! run_adrci "$PURGE_BODY"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "adrci PURGE failed"
    exit "$EX_GENERAL"
  fi

  # postcheck: adrci still reports a valid home (purge did not corrupt ADR).
  verify_adr() { run_adrci "SHOW HOMES;" | grep -qiE 'diag|ADR Home' ; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "ADR still reports home(s) after purge" -- verify_adr; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "post-purge ADR verification failed"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false adr_purge_done 1
  log_event "$SKILL" "$TASK" "$TIER" false ok trace_age_days="$TRACE_AGE_DAYS" alert_age_days="$ALERT_AGE_DAYS" -- "ADR trace/log purge complete"
  exit "$EX_OK"
}

main
