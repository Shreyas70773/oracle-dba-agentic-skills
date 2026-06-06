#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# dst_prepare.sh - Run the REVERSIBLE Time Zone (DST) PREPARE/analysis phase for an
# applied DST patch. After an OS-side DST patch stages newer timezone files into the
# ORACLE_HOME, the database must still be upgraded to the new DSTv. This script runs
# only the SAFE half: report current vs available DST version (sql/dst_status.sql)
# and, on --execute, the DBMS_DST PREPARE analysis (sql/dst_prepare.sql) which finds
# the TSTZ data that WOULD change and any error rows — WITHOUT modifying application
# data. The destructive UPGRADE phase (DBMS_DST.BEGIN_UPGRADE/UPGRADE_DATABASE, which
# rewrites TSTZ data) is TIER 3 and lives in references/runbooks.md#dst-apply.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). The connection
# user needs EXECUTE on DBMS_DST and access to the sys.dst$* tables (granted out of
# band per site policy); no SYSDBA, no plaintext credentials.
#
#   --dry-run (DEFAULT) report current/available DST version only (read-only); the
#                       PREPARE analysis is described but NOT run.
#   --execute           run the DBMS_DST PREPARE analysis and produce a READY/HAS_ERRORS
#                       verdict; still changes NO application data.
#
# Idempotent: dst_prepare.sql ENDs any stale PREPARE window before re-preparing, and
# refuses to touch an in-flight UPGRADE window. Re-running is safe.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_TARGET_DST   target DST version (integer). If unset, the SQL uses the highest
#                    version available in the ORACLE_HOME (DBMS_DST.GET_LATEST...).
#
# 19c & 23ai: DBMS_DST PREPARE/FIND_AFFECTED_TABLES identical. See version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="patching"
TASK="dst-prepare"
TIER="T2"

TARGET_DST="${ODB_TARGET_DST:-}"

print_banner "$TIER" "REVERSIBLE" "DBMS_DST PREPARE/analysis (no TSTZ data change) ; --dry-run default, --execute to analyze"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }
for a in "$@"; do case "$a" in -h|--help) usage; exit "$EX_OK";; esac; done

require_dry_run "$@"

# Validate target version (digits only) if supplied — prevents SQL injection via DEFINE.
if [ -n "$TARGET_DST" ] && ! printf '%s' "$TARGET_DST" | grep -Eq '^[0-9]{1,3}$'; then
  echo "ERROR: ODB_TARGET_DST='$TARGET_DST' must be a small integer (DST version)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid target DST version"
  exit "$EX_USAGE"
fi

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl '$ODB_SQLCL_BIN' not found"
  exit "$EX_CONNECT"
fi

# ---- DRY-RUN: status report only -------------------------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] Reporting current vs available DST version (read-only):" >&2
  if ! connect_db "$SKILL" "$TASK" "@$SQL_DIR/dst_status.sql"; then
    exit "$EX_CONNECT"
  fi
  echo "[dry-run] On --execute this script would run DBMS_DST PREPARE analysis" >&2
  echo "[dry-run]   (find affected TSTZ tables + error rows; NO data is modified)." >&2
  echo "[dry-run] The destructive UPGRADE phase is TIER 3: references/runbooks.md#dst-apply" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop target="${TARGET_DST:-home_latest}" -- "dry-run: DST status reported; PREPARE not run"
  exit "$EX_OK"
fi

# ---- EXECUTE: PREPARE analysis ---------------------------------------------
# Precheck: an UPGRADE window must NOT already be open (the SQL also guards this).
dst_state_ok() {
  connect_db "$SKILL" "$TASK" \
    "SELECT property_value FROM database_properties WHERE property_name='DST_UPGRADE_STATE';" \
    | grep -vqi 'UPGRADE'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "no DST UPGRADE window already open" -- dst_state_ok; then
  echo "ERROR: a DST UPGRADE window appears open. PREPARE refuses to touch it." >&2
  echo "       See references/runbooks.md#dst-apply to complete/abort the upgrade." >&2
  exit "$EX_PRECHECK"
fi

# Determine the DEFINE for the target version: explicit, or resolve home-latest.
DEFN=""
if [ -n "$TARGET_DST" ]; then
  DEFN="DEFINE TARGET_DST=$TARGET_DST
"
else
  # Resolve the highest available version from the home so the SQL has a concrete value.
  latest="$(connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF
SET FEEDBACK OFF
SELECT 'LATEST=' || DBMS_DST.GET_LATEST_TIMEZONE_VERSION FROM dual;" 2>/dev/null \
    | grep -Eo 'LATEST=[0-9]+' | head -1 | cut -d= -f2)"
  if [ -z "$latest" ]; then
    echo "ERROR: could not resolve latest DST version from the home; set ODB_TARGET_DST." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "could not resolve home-latest DST version"
    exit "$EX_PRECHECK"
  fi
  TARGET_DST="$latest"
  DEFN="DEFINE TARGET_DST=$TARGET_DST
"
fi

echo "----- DBMS_DST PREPARE analysis to DST version $TARGET_DST (no data change) -----" >&2
set +e
prep_out="$(connect_db "$SKILL" "$TASK" "${DEFN}@$SQL_DIR/dst_prepare.sql")"
prep_rc=$?
set -e
printf '%s\n' "$prep_out" | _odb_redact

if [ "$prep_rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$TARGET_DST" -- "DST PREPARE analysis failed"
  exit "$EX_GENERAL"
fi

affected="$(printf '%s' "$prep_out" | grep -Eo 'KEYVAL dst_affected_tables=[0-9]+' | head -1 | cut -d= -f2)"
errors="$(printf '%s' "$prep_out"   | grep -Eo 'KEYVAL dst_error_rows=[0-9]+'      | head -1 | cut -d= -f2)"
emit_metric "$SKILL" "$TASK" "$TIER" false dst_affected_tables "${affected:-unknown}"
emit_metric "$SKILL" "$TASK" "$TIER" false dst_error_rows "${errors:-unknown}"

# Postcheck: PREPARE produced a READY verdict (zero error rows). HAS_ERRORS is a real
# finding the operator must clear before the T3 upgrade — surface it as precheck-fail.
if printf '%s' "$prep_out" | grep -q 'KEYVAL dst_prepare_verdict=READY'; then
  log_event "$SKILL" "$TASK" "$TIER" false ok target="$TARGET_DST" affected="${affected:-?}" errors="${errors:-0}" -- "DST PREPARE READY; proceed to T3 upgrade window when scheduled"
  echo "DST PREPARE verdict: READY (affected_tables=${affected:-?}, error_rows=${errors:-0})." >&2
  echo "Next: schedule the TIER-3 upgrade window -> references/runbooks.md#dst-apply" >&2
  exit "$EX_OK"
else
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" target="$TARGET_DST" errors="${errors:-?}" -- "DST PREPARE found error rows; resolve before upgrade"
  echo "DST PREPARE verdict: HAS_ERRORS (error_rows=${errors:-?})." >&2
  echo "Inspect sys.dst\$error_table and fix offending TSTZ data BEFORE the upgrade." >&2
  exit "$EX_PRECHECK"
fi
