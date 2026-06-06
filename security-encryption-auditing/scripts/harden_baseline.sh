#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Security baseline / CIS hardening — REMEDIATE half (L2). Applies ONE allow-listed,
# reversible security initialization parameter via sql/baseline_param_apply.sql through
# the SQLcl saved connection dba_ai_conn (wallet-backed). The allow-list (enforced both
# here and in-DB) covers only demonstrably-reversible, non-structural params
# (sec_*, sql92_security, remote_os_authent, audit_sys_operations, o7_dictionary_*, ...).
#
# Reversible: the PRIOR value is captured and logged before the change; rollback = run
# again with the prior value. Idempotent: if the running value already matches, no-op.
# Structural / Vault / TDE controls are NOT done here — they are T3 (references/runbooks.md).
#
#   --dry-run (DEFAULT) shows current value + the ALTER SYSTEM plan; changes nothing.
#   --execute           applies it, then verifies the new value (postcheck).
#
# Usage:
#   harden_baseline.sh --param sec_max_failed_login_attempts --value 3 [--scope BOTH] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="security"
TASK="harden-baseline"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_DIR="$SCRIPT_DIR/../sql"
APPLY_SQL="$SQL_DIR/baseline_param_apply.sql"
STATUS_SQL="$SQL_DIR/baseline_param_status.sql"

# Allow-list mirrored from baseline_param_apply.sql (defence in depth at the wrapper).
ALLOWED="sec_case_sensitive_logon sec_max_failed_login_attempts \
sec_protocol_error_further_action sec_protocol_error_trace_action sql92_security \
remote_os_authent os_authent_prefix audit_sys_operations o7_dictionary_accessibility \
resource_limit global_names remote_login_passwordfile"

PARAM=""
VALUE=""
SCOPE="BOTH"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --param NAME --value VAL [--scope BOTH|SPFILE|MEMORY] [--dry-run|--execute]
  --param NAME   Allow-listed reversible security parameter:
                 $ALLOWED
  --value VAL    Desired value.
  --scope SCOPE  BOTH (default), SPFILE, or MEMORY.
  --dry-run      Preview only (DEFAULT).  --execute  Apply.
In-DB via SQLcl saved connection dba_ai_conn (wallet). No credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --param)   PARAM="${2:?value required}"; shift 2 ;;
    --value)   VALUE="${2:?value required}"; shift 2 ;;
    --scope)   SCOPE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "apply ONE reversible baseline parameter ; --dry-run default, --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$PARAM" ] || [ -z "$VALUE" ]; then
  echo "ERROR: --param and --value are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --param/--value"
  exit "$EX_USAGE"
fi
PARAM_LC="$(printf '%s' "$PARAM" | tr '[:upper:]' '[:lower:]')"
# Validate against allow-list.
allowed_ok="no"
for p in $ALLOWED; do [ "$p" = "$PARAM_LC" ] && allowed_ok="yes" && break; done
if [ "$allowed_ok" != "yes" ]; then
  echo "ERROR: parameter '$PARAM_LC' is not in the reversible baseline allow-list. Use a runbook for structural params." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" blocked code="$EX_USAGE" param="$PARAM_LC" -- "param not allow-listed; T3 runbook required"
  exit "$EX_USAGE"
fi
# Validate value shape (digits, or a safe identifier/boolean) to prevent injection.
if ! printf '%s' "$VALUE" | grep -Eq '^[A-Za-z0-9_.-]+$'; then
  echo "ERROR: --value '$VALUE' contains unsupported characters." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid value characters"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$SCOPE" | tr '[:lower:]' '[:upper:]')" in
  BOTH|SPFILE|MEMORY) SCOPE="$(printf '%s' "$SCOPE" | tr '[:lower:]' '[:upper:]')" ;;
  *) echo "ERROR: --scope must be BOTH|SPFILE|MEMORY." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid scope"
     exit "$EX_USAGE" ;;
esac

read_current() { connect_db "$SKILL" "$TASK" "DEFINE PARAM_NAME=$PARAM_LC
@$STATUS_SQL"; }

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] CURRENT value:" >&2
  read_current || true
  echo "[dry-run] WOULD run: ALTER SYSTEM SET $PARAM_LC=$VALUE SCOPE=$SCOPE" >&2
  echo "          (idempotent: if already set, no-op; prior value is captured for rollback on --execute)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop param="$PARAM_LC" value="$VALUE" scope="$SCOPE" -- "dry-run preview; --execute to apply"
  exit "$EX_OK"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
OUT="$(connect_db "$SKILL" "$TASK" "DEFINE PARAM_NAME=$PARAM_LC
DEFINE PARAM_VALUE=$VALUE
DEFINE PARAM_SCOPE=$SCOPE
@$APPLY_SQL")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" param="$PARAM_LC" -- "baseline parameter apply failed"
  exit "$EX_GENERAL"
fi

# Capture the prior value for the audit log (rollback hint). Never fatal.
prior="$(printf '%s' "$OUT" | sed -n 's/.*KEYVAL PRIORVALUE=\([^ ]*\).*/\1/p' | tail -1)"
[ -n "$prior" ] && log_event "$SKILL" "$TASK" "$TIER" false ok param="$PARAM_LC" prior_value="$prior" -- "prior value captured for rollback"

# Postcheck only for MEMORY/BOTH (SPFILE-only changes apply on next restart).
if [ "$SCOPE" != "SPFILE" ]; then
  post_param() {
    connect_db "$SKILL" "$TASK" "DEFINE PARAM_NAME=$PARAM_LC
@$STATUS_SQL" | grep -Eqi "CURVALUE_${PARAM_LC}=${VALUE}\b|CURVALUE_${PARAM_LC}=${VALUE}$"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "$PARAM_LC = $VALUE in memory" -- post_param; then
    exit "$EX_POSTCHECK"
  fi
else
  log_event "$SKILL" "$TASK" "$TIER" false ok param="$PARAM_LC" scope=SPFILE -- "SPFILE-only change; takes effect on next instance restart (no in-memory postcheck)"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false baseline_param_applied 1
log_event "$SKILL" "$TASK" "$TIER" false ok param="$PARAM_LC" value="$VALUE" scope="$SCOPE" -- "baseline parameter applied (rollback: re-run with prior value '${prior:-?}')"
exit "$EX_OK"
