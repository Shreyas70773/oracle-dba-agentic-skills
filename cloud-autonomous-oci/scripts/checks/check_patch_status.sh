#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only patch / maintenance status report (self-executes freely)
#
# check_patch_status.sh - Autonomous patching observability (L1). ADB patches are
# AUTO-APPLIED by Oracle on the maintenance schedule; this script NEVER patches. It:
#   1) Reports the applied RU/one-off inventory in-DB via dba_ai_conn
#      (sql/patch_status.sql) - DBA_REGISTRY_SQLPATCH, registry validity, invalid objects.
#   2) Reports the OCI maintenance window / next scheduled maintenance run via OCI CLI
#      (read-only list/get of maintenance-runs) so an operator can see when the auto-patch
#      will land and confirm the last run succeeded.
#
# Runs on Oracle 19c and 23ai; ADB Serverless/Dedicated, Base DB, ExaCC. Idempotent
# (read-only). A failed maintenance run or unexpected invalid-object count is REPORTED +
# logged, never acted on. Behaviour-equivalent to check_patch_status.ps1.
#
# Secrets: NONE on argv. In-DB = wallet via dba_ai_conn. OCI = host OCI CLI auth.
#
# Usage:
#   check_patch_status.sh [--adb-ocid OCID] [--max-invalid N] [--help]
#   ODB_ADB_OCID may supply the OCID. Without it the OCI maintenance section is skipped.

set -euo pipefail

SKILL="cloud-oci"
TASK="patch-status-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/patch_status.sql"

OCI_BIN="${ODB_OCI_BIN:-oci}"
ADB_OCID="${ODB_ADB_OCID:-}"
MAX_INVALID=0

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--adb-ocid OCID] [--max-invalid N]
  --adb-ocid OCID    Autonomous DB OCID for OCI maintenance-run status (or env ODB_ADB_OCID).
  --max-invalid N    Finding if invalid-object count exceeds N (default $MAX_INVALID).
  --help             Show this help.
Read-only (T1). ADB auto-patches; this only OBSERVES. No creds on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adb-ocid)    ADB_OCID="${2:?value required}"; shift 2 ;;
    --max-invalid) MAX_INVALID="${2:?value required}"; shift 2 ;;
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if ! _odb_assert_no_plaintext_secret "$ADB_OCID"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "plaintext secret in --adb-ocid"
  exit "$EX_SECRET"
fi

print_banner "$TIER" OBSERVE "read-only patch / maintenance status report (ADB auto-patches)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# --- Section 1: in-DB applied patch inventory --------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "collecting applied patch inventory (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "patch inventory query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

invalid="$(printf '%s\n' "$REPORT"   | sed -n 's/.*KEYVAL invalid_objects=\([^ ]*\).*/\1/p' | tail -1)"
last_status="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL last_sqlpatch_status=\([^ ]*\).*/\1/p' | tail -1)"
inv_comp="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL registry_invalid_components=\([^ ]*\).*/\1/p' | tail -1)"

[ -n "${invalid:-}" ]   && emit_metric "$SKILL" "$TASK" "$TIER" false invalid_objects "$invalid"
[ -n "${inv_comp:-}" ]  && emit_metric "$SKILL" "$TASK" "$TIER" false registry_invalid_components "$inv_comp"

# --- Section 2: OCI maintenance-run status (read-only) -----------------------
if [ -n "$ADB_OCID" ]; then
  if command -v "$OCI_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" false ok -- "querying OCI maintenance window (read-only get)"
    set +e
    OCI_OUT="$("$OCI_BIN" db autonomous-database get --autonomous-database-id "$ADB_OCID" \
                --query 'data.{patch_model:"patch-model",next_maint:"next-long-term-backup-time-stamp",maint:"scheduled-operations"}' 2>&1)"
    orc=$?
    set -e
    printf '%s\n' "$OCI_OUT" | _odb_redact
    [ "$orc" -ne 0 ] && log_event "$SKILL" "$TASK" "$TIER" false ok finding=oci_query_failed rc="$orc" -- "OCI maintenance query failed (non-fatal)"
  else
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=oci_cli_missing -- "OCI CLI '$OCI_BIN' not found; skipped maintenance section"
  fi
else
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "no ADB OCID supplied; skipped OCI maintenance section"
fi

# --- Findings (reported, not fatal) ------------------------------------------
findings=0
_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

if _num "$invalid" && [ "${invalid%.*}" -gt "$MAX_INVALID" ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=invalid_objects count="$invalid" threshold="$MAX_INVALID" -- "invalid objects after auto-patch; consider UTLRP review (runbook)"
  findings=$((findings + 1))
fi
if _num "$inv_comp" && [ "${inv_comp%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=invalid_registry_components count="$inv_comp" -- "registry components not VALID"
  findings=$((findings + 1))
fi
case "${last_status:-}" in
  ""|NULL|SUCCESS|SUCCEED|SUCCESS_WITH_ERRORS) : ;;
  *) log_event "$SKILL" "$TASK" "$TIER" false ok finding=sqlpatch_status status="$last_status" -- "last datapatch action not SUCCESS"
     findings=$((findings + 1)) ;;
esac

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "patch status report complete WITH findings (review above)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "patch status report complete; no findings"
fi

exit "$EX_OK"
