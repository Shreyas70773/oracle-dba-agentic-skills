#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only capacity / reporting runner (self-executes freely)
#
# Capacity Planning & Reporting — read-only report driver (L1/L2/L3 reporting).
# Runs ONE of the skill's read-only sql/*.sql reports through the SQLcl saved
# connection dba_ai_conn (wallet-backed) and turns the KEYVAL lines the report
# emits into structured metrics + threshold findings. NO DML, NO DDL — every
# report this driver runs is OBSERVE-only.
#
# Reports (all T1 read-only):
#   status         -> sql/status_report.sql            daily/weekly DB status snapshot
#   space-trend    -> sql/space_trend_report.sql       space usage + growth trend
#   resource       -> sql/resource_utilization_report.sql  CPU/mem/IO/sessions
#   sla            -> sql/sla_uptime_report.sql         availability / SLA
#   forecast       -> sql/growth_forecast.sql           OLS growth forecast / days-to-full
#   recommendation -> sql/capacity_recommendation.sql   prioritised capacity advice (advice only)
#   chargeback     -> sql/chargeback_report.sql         showback / chargeback cost allocation
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent by nature (read-only). Safe to schedule frequently.
#
# Usage:
#   run_report.sh --report status [--warn-ts-pct N] [--warn-fra-pct N]
#                 [--warn-days-full N] [--warn-sess-pct N] [--help]
#
# Findings (stale/over-threshold) are reported AND logged but do NOT fail the
# script — monitoring surfaces, it does not crash. Use the KEYVAL metrics in the
# output / log to drive alerting downstream.
#
# Exit codes (see _common conventions): 0 ok, 2 usage, 4 connect.

set -euo pipefail

SKILL="capacity"
TIER="T1"

# This script lives in scripts/checks/, so _common is three levels up and sql/ is
# two levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"
SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"

REPORT=""
# Threshold defaults (used only to raise non-fatal findings from the KEYVALs).
WARN_TS_PCT=85         # tablespace used % of autoextend ceiling
WARN_FRA_PCT=85        # FRA % used
WARN_DAYS_FULL=60      # forecast days-to-full
WARN_SESS_PCT=85       # sessions/processes utilization

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --report <name> [thresholds] [--help]
  --report NAME       One of: status | space-trend | resource | sla |
                      forecast | recommendation | chargeback   (required).
  --warn-ts-pct N     Finding if any tablespace used% >= N (default $WARN_TS_PCT).
  --warn-fra-pct N    Finding if FRA used% >= N (default $WARN_FRA_PCT).
  --warn-days-full N  Finding if a forecast days-to-full <= N (default $WARN_DAYS_FULL).
  --warn-sess-pct N   Finding if sessions used% >= N (default $WARN_SESS_PCT).
  --help              Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --report)         REPORT="${2:?value required}"; shift 2 ;;
    --warn-ts-pct)    WARN_TS_PCT="${2:?value required}"; shift 2 ;;
    --warn-fra-pct)   WARN_FRA_PCT="${2:?value required}"; shift 2 ;;
    --warn-days-full) WARN_DAYS_FULL="${2:?value required}"; shift 2 ;;
    --warn-sess-pct)  WARN_SESS_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$REPORT" in
  status)         SQL_FILE="status_report.sql"; TASK="status-report-l1" ;;
  space-trend)    SQL_FILE="space_trend_report.sql"; TASK="space-trend-l2" ;;
  resource)       SQL_FILE="resource_utilization_report.sql"; TASK="resource-report-l2" ;;
  sla)            SQL_FILE="sla_uptime_report.sql"; TASK="sla-report-l2" ;;
  forecast)       SQL_FILE="growth_forecast.sql"; TASK="growth-forecast-l3" ;;
  recommendation) SQL_FILE="capacity_recommendation.sql"; TASK="capacity-rec-l3" ;;
  chargeback)     SQL_FILE="chargeback_report.sql"; TASK="chargeback-l3" ;;
  "") echo "ERROR: --report is required." >&2; usage; exit "$EX_USAGE" ;;
  *)  echo "ERROR: unknown --report '$REPORT'." >&2; usage; exit "$EX_USAGE" ;;
esac

SQL_PATH="$SQL_DIR/$SQL_FILE"
print_banner "$TIER" OBSERVE "read-only $REPORT report"

if [ ! -f "$SQL_PATH" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_PATH"
  exit "$EX_GENERAL"
fi

# Precheck: instance reachable via the saved connection (read-only probe).
# connect_db is a sourced function; precheck runs it in-process (no subshell).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" -- "running read-only $REPORT report"

# Run the report. connect_db echoes (redacted) SQLcl output to stdout.
set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_PATH")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" report="$REPORT" -- "$REPORT report query failed"
  exit "$rc"
fi
printf '%s\n' "$OUT"

# ---- helpers to extract KEYVALs --------------------------------------------
_kv()  { printf '%s\n' "$OUT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }
findings=0

# ---- per-report metrics + threshold findings -------------------------------
case "$REPORT" in
  status)
    up="$(_kv uptime_days)"; tspct="$(_kv max_ts_used_pct)"; fra="$(_kv fra_pct_used)"
    sev1="$(_kv sev1_errors_window)"; blk="$(_kv blocked_sessions)"
    _num "$up"    && emit_metric "$SKILL" "$TASK" "$TIER" false uptime_days "$up"
    _num "$tspct" && emit_metric "$SKILL" "$TASK" "$TIER" false max_ts_used_pct "$tspct"
    _num "$fra"   && emit_metric "$SKILL" "$TASK" "$TIER" false fra_pct_used "$fra"
    _num "$sev1"  && emit_metric "$SKILL" "$TASK" "$TIER" false sev1_errors_window "$sev1"
    if _num "$tspct" && awk "BEGIN{exit !($tspct >= $WARN_TS_PCT)}"; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=tablespace_pressure used_pct="$tspct" threshold="$WARN_TS_PCT" -- "a tablespace is near its ceiling"; findings=$((findings+1)); fi
    if _num "$fra" && awk "BEGIN{exit !($fra >= $WARN_FRA_PCT)}"; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=fra_pressure fra_pct="$fra" threshold="$WARN_FRA_PCT" -- "FRA usage near ceiling"; findings=$((findings+1)); fi
    if _num "$sev1" && [ "${sev1%.*}" -gt 0 ] 2>/dev/null; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=sev1_errors count="$sev1" -- "severity-1 alert-log errors in window"; findings=$((findings+1)); fi
    if _num "$blk" && [ "${blk%.*}" -gt 0 ] 2>/dev/null; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=blocked_sessions count="$blk" -- "blocked sessions present"; findings=$((findings+1)); fi
    ;;
  space-trend)
    tot="$(_kv db_total_gb)"; tspct="$(_kv max_ts_used_pct)"
    _num "$tot"   && emit_metric "$SKILL" "$TASK" "$TIER" false db_total_gb "$tot"
    _num "$tspct" && emit_metric "$SKILL" "$TASK" "$TIER" false max_ts_used_pct "$tspct"
    if _num "$tspct" && awk "BEGIN{exit !($tspct >= $WARN_TS_PCT)}"; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=tablespace_pressure used_pct="$tspct" threshold="$WARN_TS_PCT" -- "a tablespace is near its ceiling"; findings=$((findings+1)); fi
    ;;
  resource)
    cpu="$(_kv host_cpu_pct)"; aas="$(_kv avg_active_sessions)"; sess="$(_kv sessions_used_pct)"
    _num "$cpu"  && emit_metric "$SKILL" "$TASK" "$TIER" false host_cpu_pct "$cpu"
    _num "$aas"  && emit_metric "$SKILL" "$TASK" "$TIER" false avg_active_sessions "$aas"
    _num "$sess" && emit_metric "$SKILL" "$TASK" "$TIER" false sessions_used_pct "$sess"
    if _num "$sess" && awk "BEGIN{exit !($sess >= $WARN_SESS_PCT)}"; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=session_pressure used_pct="$sess" threshold="$WARN_SESS_PCT" -- "sessions near configured limit"; findings=$((findings+1)); fi
    ;;
  sla)
    avail="$(_kv availability_pct)"; tgt="$(_kv sla_target_pct)"; stat="$(_kv sla_status)"
    _num "$avail" && emit_metric "$SKILL" "$TASK" "$TIER" false availability_pct "$avail"
    if [ "${stat:-}" = "BREACH" ]; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=sla_breach availability_pct="$avail" target_pct="$tgt" -- "availability below SLA target in window"; findings=$((findings+1)); fi
    ;;
  forecast)
    src="$(_kv forecast_source)"; n="$(_kv forecast_tablespaces)"
    [ -n "${src:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false forecast_source "$src"
    # Scan every per-tablespace days-to-full KEYVAL (fc_<ts>_days_to_full=N).
    while IFS= read -r dtf; do
      [ -z "$dtf" ] && continue
      _num "$dtf" || continue
      if awk "BEGIN{exit !($dtf <= $WARN_DAYS_FULL)}"; then
        log_event "$SKILL" "$TASK" "$TIER" false ok finding=forecast_days_to_full days="$dtf" threshold="$WARN_DAYS_FULL" -- "a tablespace forecast to fill within window"; findings=$((findings+1)); fi
    done < <(printf '%s\n' "$OUT" | sed -n 's/.*KEYVAL fc_.*_days_to_full=\([0-9.]*\).*/\1/p')
    ;;
  recommendation)
    recs="$(_kv recommendations)"
    _num "$recs" && emit_metric "$SKILL" "$TASK" "$TIER" false recommendations "$recs"
    if _num "$recs" && [ "${recs%.*}" -gt 0 ] 2>/dev/null; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=capacity_recommendations count="$recs" -- "capacity recommendations produced (advice only; provisioning is T3)"; findings=$((findings+1)); fi
    ;;
  chargeback)
    total="$(_kv chargeback_total_month)"
    _num "$total" && emit_metric "$SKILL" "$TASK" "$TIER" false chargeback_total_month "$total"
    ;;
esac

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" findings="$findings" -- "$REPORT report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" findings=0 -- "$REPORT report complete; no threshold findings"
fi

exit "$EX_OK"
