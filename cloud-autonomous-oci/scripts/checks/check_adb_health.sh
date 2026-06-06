#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Autonomous Database health report (self-executes freely)
#
# check_adb_health.sh - Autonomous DB monitoring (L1). Two read-only sources:
#   1) In-DB health/resource report via SQLcl MCP saved connection dba_ai_conn
#      (sql/autonomous_db_monitoring.sql) — sessions, CPU, storage, blockers.
#   2) OCI control-plane lifecycle status via the OCI CLI (LifecycleState, AVAILABLE,
#      auto-scaling flags, OCPU/storage) — strictly `oci ... get/list`, never mutating.
#
# Runs on Oracle 19c and 23ai; ADB Serverless and Dedicated. Idempotent (read-only),
# safe to schedule. A threshold breach (CPU/storage/blocked sessions or a non-AVAILABLE
# lifecycle state) is REPORTED + logged but does NOT fail the script — monitoring
# surfaces, it does not act. Behaviour-equivalent to check_adb_health.ps1.
#
# Secrets: NONE on argv. In-DB auth = wallet via dba_ai_conn. OCI auth = the OCI CLI
# config/instance-principal already configured on the host (~/.oci/config or
# OCI_CLI_AUTH=instance_principal) — never passed here.
#
# Usage:
#   check_adb_health.sh [--adb-ocid OCID] [--max-cpu-pct N] [--max-storage-pct N] [--help]
#   ODB_ADB_OCID may supply the OCID instead of --adb-ocid. If no OCID is available the
#   OCI control-plane section is skipped and only the in-DB report runs.

set -euo pipefail

SKILL="cloud-oci"
TASK="adb-monitoring-l1"
TIER="T1"

# scripts/checks/ -> _common is three levels up.
. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/autonomous_db_monitoring.sql"

OCI_BIN="${ODB_OCI_BIN:-oci}"
ADB_OCID="${ODB_ADB_OCID:-}"
MAX_CPU_PCT=85
MAX_STORAGE_PCT=85

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--adb-ocid OCID] [--max-cpu-pct N] [--max-storage-pct N]
  --adb-ocid OCID        Autonomous DB OCID for the OCI control-plane status (or env ODB_ADB_OCID).
  --max-cpu-pct N        Finding if host CPU% exceeds N (default $MAX_CPU_PCT).
  --max-storage-pct N    Finding if max tablespace used% exceeds N (default $MAX_STORAGE_PCT).
  --help                 Show this help.
Read-only (T1). In-DB via dba_ai_conn (wallet); OCI via host OCI CLI auth. No creds on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adb-ocid)       ADB_OCID="${2:?value required}"; shift 2 ;;
    --max-cpu-pct)    MAX_CPU_PCT="${2:?value required}"; shift 2 ;;
    --max-storage-pct)MAX_STORAGE_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Guard: an OCID arg must never carry a credential pattern.
if ! _odb_assert_no_plaintext_secret "$ADB_OCID"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "plaintext secret in --adb-ocid"
  exit "$EX_SECRET"
fi

print_banner "$TIER" OBSERVE "read-only Autonomous DB health report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# --- Section 1: in-DB report via dba_ai_conn ---------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting in-DB Autonomous health (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "in-DB monitoring query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

cpu_pct="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL host_cpu_pct=\([^ ]*\).*/\1/p' | tail -1)"
stor_pct="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL max_tbs_pct_used=\([^ ]*\).*/\1/p' | tail -1)"
blocked="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL blocked_sessions=\([^ ]*\).*/\1/p' | tail -1)"
aas="$(printf '%s\n' "$REPORT"      | sed -n 's/.*KEYVAL avg_active_sessions=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${cpu_pct:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false host_cpu_pct "$cpu_pct"
[ -n "${stor_pct:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false max_tbs_pct_used "$stor_pct"
[ -n "${blocked:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false blocked_sessions "$blocked"
[ -n "${aas:-}" ]      && emit_metric "$SKILL" "$TASK" "$TIER" false avg_active_sessions "$aas"

# --- Section 2: OCI control-plane lifecycle (read-only) ----------------------
lifecycle="unknown"
if [ -n "$ADB_OCID" ]; then
  if command -v "$OCI_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" false ok -- "querying OCI control-plane status (read-only get)"
    set +e
    OCI_OUT="$("$OCI_BIN" db autonomous-database get --autonomous-database-id "$ADB_OCID" \
                --query 'data.{state:"lifecycle-state",cpu:"cpu-core-count",ecpu:"compute-count",storage_tb:"data-storage-size-in-tbs",autoscale:"is-auto-scaling-enabled",storage_autoscale:"is-auto-scaling-for-storage-enabled"}' \
                2>&1)"
    orc=$?
    set -e
    printf '%s\n' "$OCI_OUT" | _odb_redact
    if [ "$orc" -eq 0 ]; then
      lifecycle="$(printf '%s\n' "$OCI_OUT" | sed -n 's/.*"state": *"\([^"]*\)".*/\1/p' | tail -1)"
      [ -n "$lifecycle" ] && emit_metric "$SKILL" "$TASK" "$TIER" false adb_lifecycle_state "$lifecycle"
    else
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=oci_query_failed rc="$orc" -- "OCI control-plane query failed (non-fatal); check OCI CLI auth"
    fi
  else
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=oci_cli_missing -- "OCI CLI '$OCI_BIN' not found; skipped control-plane section"
  fi
else
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "no ADB OCID supplied; skipped OCI control-plane section"
fi

# --- Findings (reported, not fatal) ------------------------------------------
findings=0
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

if _num "$cpu_pct" && awk "BEGIN{exit !($cpu_pct > $MAX_CPU_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=high_cpu pct="$cpu_pct" threshold="$MAX_CPU_PCT" -- "host CPU above threshold"
  findings=$((findings + 1))
fi
if _num "$stor_pct" && awk "BEGIN{exit !($stor_pct > $MAX_STORAGE_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=high_storage pct="$stor_pct" threshold="$MAX_STORAGE_PCT" -- "tablespace usage above threshold"
  findings=$((findings + 1))
fi
if _num "$blocked" && [ "${blocked%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=blocked_sessions count="$blocked" -- "user sessions are blocked"
  findings=$((findings + 1))
fi
if [ -n "$ADB_OCID" ] && [ "$lifecycle" != "AVAILABLE" ] && [ "$lifecycle" != "unknown" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=adb_not_available state="$lifecycle" -- "ADB lifecycle state is not AVAILABLE"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "ADB health report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "ADB health report complete; no threshold findings"
fi

exit "$EX_OK"
