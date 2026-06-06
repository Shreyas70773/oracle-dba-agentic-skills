#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only logical-replication / GoldenGate health triage
#
# Logical-replication troubleshooting collector for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# WHAT THIS DOES (the read-only L1 automation behind the L3 "Logical replication
# troubleshooting" task):
#   * Runs the in-DB diagnostics (sql/logical_repl_diagnostics.sql) + lag gate
#     (sql/replication_lag.sql) via the wallet-backed connection dba_ai_conn.
#   * OPTIONALLY collects the host-side GoldenGate status by feeding a READ-ONLY OBEY
#     script to the admin client (INFO ALL / LAG / STATS / DETAIL). These are pure
#     reporting commands -- no START/STOP/ALTER. This part is mechanism "script"
#     because SQLcl MCP (restrict level 4) cannot run host commands; it will later
#     front the guarded oracle-dba-ops MCP.
#   * Bundles everything into a timestamped triage report under the canonical log dir.
#
# T1: read-only. No dry-run needed (changes nothing). Safe to self-execute / schedule.
#   The actual FIXES (re-position Extract, SKIPTRANSACTION, reinstantiate, repair a
#   corrupt trail) are TIER 3 -> references/runbooks.md#logical-repl-troubleshooting.
#
# Usage:
#   logical_repl_healthcheck.sh [--max-lag-secs N] [--adminclient PATH] [--obey-host HOST:PORT]
#
# Options:
#   --max-lag-secs N    fail (exit 7) if apply latency exceeds N seconds (default: just report)
#   --adminclient PATH  path to GoldenGate admin client / ggsci (enables host-side INFO)
#   --connect-url URL   admin-client CONNECT target, e.g. https://host:9100 deployment X
#                       (CONNECT uses wallet/credential-store alias; NEVER a password here)
#   -h | --help
#
# Exit codes: 0 ok, 2 usage, 4 connect, 7 postcheck (lag breach). Read-only.

set -euo pipefail

SKILL="goldengate"
TASK="logical-repl-troubleshoot"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "logical-replication troubleshooting collector ; read-only"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

MAX_LAG=""
ADMINCLIENT=""
CONNECT_URL=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-lag-secs) MAX_LAG="${2:?}"; shift 2 ;;
    --adminclient)  ADMINCLIENT="${2:?}"; shift 2 ;;
    --connect-url)  CONNECT_URL="${2:?}"; shift 2 ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Guard: CONNECT URL must not carry a plaintext password.
case "$CONNECT_URL" in
  *password=*|*PASSWORD=*|*//*:*@*)
    echo "ERROR: --connect-url must not contain a password; use a credential-store alias." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "plaintext in connect-url rejected"
    exit "$EX_SECRET" ;;
esac

REPORT_DIR="$ODB_LOG_ROOT/$SKILL"
mkdir -p "$REPORT_DIR" 2>/dev/null || true
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REPORT="$REPORT_DIR/repl_triage_${STAMP}.txt"

log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" -- "starting logical-replication triage (read-only)"

# ---- 1. in-DB diagnostics via dba_ai_conn ----
{
  echo "===================================================================="
  echo " GoldenGate / logical-replication triage  $STAMP"
  echo "===================================================================="
  echo "--- in-DB diagnostics (dba_ai_conn) ---"
} > "$REPORT"

if ! connect_db "$SKILL" "$TASK" "@$SQL_DIR/logical_repl_diagnostics.sql" >> "$REPORT" 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "diagnostics SQL connect failed"
  echo "WARNING: in-DB diagnostics failed to run (see $REPORT)." >&2
fi

# ---- 2. lag gate (optional fail on breach) ----
LAG_RC=0
{
  echo ""
  echo "--- replication lag ---"
} >> "$REPORT"
if [ -n "$MAX_LAG" ]; then
  set +e
  connect_db "$SKILL" "$TASK" \
    "VARIABLE max_lag_secs NUMBER
EXEC :max_lag_secs := $MAX_LAG;
@$SQL_DIR/replication_lag.sql" >> "$REPORT" 2>&1
  LAG_RC=$?
  set -e
else
  connect_db "$SKILL" "$TASK" "@$SQL_DIR/replication_lag.sql" >> "$REPORT" 2>&1 || true
fi

# ---- 3. optional host-side admin-client INFO (read-only OBEY) ----
if [ -n "$ADMINCLIENT" ]; then
  {
    echo ""
    echo "--- host-side GoldenGate status (read-only INFO/LAG/STATS) ---"
  } >> "$REPORT"
  if command -v "$ADMINCLIENT" >/dev/null 2>&1 || [ -x "$ADMINCLIENT" ]; then
    OBEY_TMP="$(mktemp -t gg_info.XXXXXX)"
    trap 'rm -f "$OBEY_TMP"' EXIT
    {
      [ -n "$CONNECT_URL" ] && echo "CONNECT $CONNECT_URL"
      echo "INFO ALL"
      echo "LAG EXTRACT *"
      echo "LAG REPLICAT *"
      echo "STATS REPLICAT *, TOTALSONLY *, LATEST"
    } > "$OBEY_TMP"
    set +e
    "$ADMINCLIENT" OBEY "$OBEY_TMP" >> "$REPORT" 2>&1
    set -e
  else
    echo "NOTE: admin client '$ADMINCLIENT' not found/executable; skipped host-side status." >> "$REPORT"
  fi
fi

echo "" >> "$REPORT"
echo "=== triage report written: $REPORT ===" >&2
cat "$REPORT" >&2 || true

emit_metric "$SKILL" "$TASK" "$TIER" false triage_report_bytes "$(wc -c < "$REPORT" 2>/dev/null || echo 0)"

if [ "$LAG_RC" -eq "$EX_POSTCHECK" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" max_lag="$MAX_LAG" -- "lag exceeds threshold; see runbook #logical-repl-troubleshooting"
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" -- "logical-replication triage complete"
exit "$EX_OK"
