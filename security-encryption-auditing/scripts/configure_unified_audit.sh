#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Standard / Unified Auditing configuration (L2). Enables or disables a named Unified
# Audit policy via sql/unified_audit_manage.sql through the SQLcl saved connection
# dba_ai_conn (wallet-backed). The policy must already be DEFINED (Oracle ships
# ORA_SECURECONFIG, ORA_LOGON_FAILURES, ORA_ACCOUNT_MGMT, ORA_DATABASE_PARAMETER on
# both 19c and 23ai); CREATEing custom policies is operator-driven (runbook #unified-audit).
#
# Reversible: AUDIT POLICY <-> NOAUDIT POLICY are exact inverses (rollback = run the
# opposite action). Idempotent: enabling an already-enabled policy is a no-op (and
# vice versa); detected via sql/unified_audit_status.sql.
#
#   --dry-run (DEFAULT) prints current status + the AUDIT/NOAUDIT plan; changes nothing.
#   --execute           applies it, then re-checks status as postcheck.
#
# Usage:
#   configure_unified_audit.sh --policy ORA_SECURECONFIG --action enable [--execute]
#   configure_unified_audit.sh --policy ORA_LOGON_FAILURES --action disable [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="security"
TASK="configure-unified-audit"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_DIR="$SCRIPT_DIR/../sql"
MANAGE_SQL="$SQL_DIR/unified_audit_manage.sql"
STATUS_SQL="$SQL_DIR/unified_audit_status.sql"

POLICY=""
ACTION="enable"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --policy NAME --action enable|disable [--dry-run|--execute]
  --policy NAME    Unified Audit policy to (de)activate (must already be defined).
  --action ACT     enable (AUDIT POLICY) or disable (NOAUDIT POLICY). Default enable.
  --dry-run        Preview only (DEFAULT).
  --execute        Apply the change.
In-DB via SQLcl saved connection dba_ai_conn (wallet). No credentials on argv.
EOF
}

# Collect args for require_dry_run (it scans for --execute/--dry-run).
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --policy)  POLICY="${2:?value required}"; shift 2 ;;
    --action)  ACTION="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "enable/disable Unified Audit policy ; --dry-run default, --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Validate inputs.
if [ -z "$POLICY" ]; then
  echo "ERROR: --policy is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --policy"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$POLICY" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --policy '$POLICY' is not a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid policy name"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')" in
  enable)  ACTION_UC="ENABLE" ;;
  disable) ACTION_UC="DISABLE" ;;
  *) echo "ERROR: --action must be enable|disable." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid action"
     exit "$EX_USAGE" ;;
esac

# Probe current status (read-only). Used for dry-run preview AND postcheck.
audit_status() { connect_db "$SKILL" "$TASK" "@$STATUS_SQL"; }

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] CURRENT Unified Audit status:" >&2
  audit_status || true
  echo "[dry-run] WOULD run: ${ACTION_UC} for policy '$POLICY'" >&2
  echo "          (idempotent: if already in target state, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop policy="$POLICY" action="$ACTION_UC" -- "dry-run preview; --execute to apply"
  exit "$EX_OK"
fi

# Precheck: dba_ai_conn reachable.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

set +e
OUT="$(connect_db "$SKILL" "$TASK" "DEFINE POLICY=$POLICY
DEFINE AU_ACTION=$ACTION_UC
@$MANAGE_SQL")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" policy="$POLICY" action="$ACTION_UC" -- "AUDIT/NOAUDIT apply failed"
  exit "$EX_GENERAL"
fi

# Postcheck: status reflects the requested state.
post_status() {
  local want; local s
  s="$(audit_status)" || return 1
  if [ "$ACTION_UC" = "ENABLE" ]; then
    printf '%s' "$s" | grep -Eqi "policy_enabled_${POLICY}=YES" \
      || printf '%s' "$s" | grep -Eqi "${POLICY}.*ENABLED|=ENABLED"
  else
    ! printf '%s' "$s" | grep -Eqi "policy_enabled_${POLICY}=YES"
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "policy $POLICY ${ACTION_UC}d" -- post_status; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false unified_audit_policy_changed 1
log_event "$SKILL" "$TASK" "$TIER" false ok policy="$POLICY" action="$ACTION_UC" -- "Unified Audit policy state ensured (rollback: run the opposite --action)"
exit "$EX_OK"
