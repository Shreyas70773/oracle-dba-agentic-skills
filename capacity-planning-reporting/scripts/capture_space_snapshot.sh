#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Capacity Planning & Reporting — daily space-metrics capture (L3 forecasting feed).
# Appends ONE measurement row per tablespace per calendar day into the skill's
# metrics repository table CPR_SPACE_SNAPSHOT, via the SQLcl saved connection
# dba_ai_conn (wallet-backed). This is the ONLY mutating mechanism in the skill
# and it is deliberately additive + idempotent:
#
#   - The underlying SQL (sql/capture_space_snapshot.sql) MERGEs on
#     (snap_day, tablespace_name): re-running on the same day UPDATEs the day's
#     row instead of duplicating it. Re-runnable safely any number of times.
#   - It performs NO DDL. If CPR_SPACE_SNAPSHOT does not exist it prints a NOTE
#     and exits 0 (noop) WITHOUT erroring — the table is created ONCE by a human
#     via the T3 runbook references/runbooks.md#metrics-repo (DDL is structural).
#
# The captured history powers space_trend_report.sql, growth_forecast.sql and
# capacity_recommendation.sql (OLS slope / days-to-full). Without it those reports
# fall back to AWR (DBA_HIST_*, Diagnostics Pack) and lose long-term retention.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
#
# Usage:
#   capture_space_snapshot.sh            # dry-run (default): previews, changes nothing
#   capture_space_snapshot.sh --execute  # MERGE today's rows into CPR_SPACE_SNAPSHOT
#   capture_space_snapshot.sh --help
#
# Exit codes (see _common conventions): 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck.

set -euo pipefail

SKILL="capacity"
TASK="capture-space-snapshot"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/capture_space_snapshot.sql"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--execute|--dry-run] [--help]
  (default)    dry-run preview — describes the capture; makes NO changes.
  --execute    MERGE one space-snapshot row per tablespace for today into
               CPR_SPACE_SNAPSHOT (idempotent on snap_day+tablespace_name).
  --help       Show this help.
T2 (reversible/additive). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
The repo table is created once by a human via runbook #metrics-repo (DDL is T3).
EOF
}

for a in "$@"; do
  case "$a" in
    --help|-h) usage; exit "$EX_OK" ;;
    --execute|--dry-run) : ;;
    *) echo "ERROR: unknown argument: $a" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "$@"
print_banner "$TIER" REVERSIBLE "capture daily space snapshot ; --dry-run default ; --execute to act"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# ---- DRY-RUN (default): preview only, change nothing -------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: @$SQL_FILE (MERGE one row/tablespace for $(date -u +%Y-%m-%d)) -----" >&2
  echo "(idempotent: MERGE on snap_day+tablespace_name; re-run updates today's rows, never duplicates)" >&2
  echo "(if CPR_SPACE_SNAPSHOT is absent the capture SQL no-ops with a NOTE — create it via runbook #metrics-repo)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to capture today's space snapshot"
  exit "$EX_OK"
fi

# ---- EXECUTE ----------------------------------------------------------------
# Precheck: instance reachable via the saved connection (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "capturing daily space snapshot (additive MERGE)"

set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "space snapshot capture failed"
  exit "$rc"
fi
printf '%s\n' "$OUT"

# Parse outcome KEYVALs the SQL emitted.
outcome="$(printf '%s\n' "$OUT" | sed -n 's/.*KEYVAL snapshot_outcome=\([^ ]*\).*/\1/p' | tail -1)"
rows="$(printf '%s\n' "$OUT"    | sed -n 's/.*KEYVAL snapshot_rows=\([^ ]*\).*/\1/p'    | tail -1)"
[ -n "${rows:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false snapshot_rows "$rows"

case "${outcome:-}" in
  noop_no_repo)
    # Table absent — the SQL deliberately no-ops. Not a failure; guide the operator.
    log_event "$SKILL" "$TASK" "$TIER" false noop reason=no_repo -- "CPR_SPACE_SNAPSHOT absent; create via runbook #metrics-repo, then re-run"
    exit "$EX_OK"
    ;;
  ok)
    # Postcheck: a row for today exists in the repo (idempotent verification).
    snap_postcheck() {
      connect_db "$SKILL" "$TASK" \
        "SELECT COUNT(*) c FROM cpr_space_snapshot WHERE snap_day = TRUNC(SYSDATE);" \
        | grep -Eq '[1-9][0-9]*'
    }
    if ! postcheck "$SKILL" "$TASK" "$TIER" "today's snapshot rows present" -- snap_postcheck; then
      exit "$EX_POSTCHECK"
    fi
    log_event "$SKILL" "$TASK" "$TIER" false ok rows="${rows:-?}" -- "daily space snapshot captured"
    exit "$EX_OK"
    ;;
  *)
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "unexpected capture outcome '${outcome:-unknown}'"
    exit "$EX_GENERAL"
    ;;
esac
