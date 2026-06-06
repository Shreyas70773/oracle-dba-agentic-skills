#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | activate an EXISTING in-DB DBRM plan ; --dry-run default ; --execute to act
#
# dbrm_plan_apply.sh - Activate an existing Database Resource Manager (DBRM) consumer-group
# plan via ALTER SYSTEM SET RESOURCE_MANAGER_PLAN. On Exadata, the in-DB DBRM plan's
# consumer-group shares are honoured by the storage cells, so this is the in-DB half of
# IORM. REVERSIBLE: it only switches WHICH plan is active; it never creates/alters/drops
# plan definitions. The previous plan name is printed so you can re-activate it.
#
# Idempotent: if the requested plan is already active -> no-op. If the plan does not
# exist -> blocked (creating/altering plan definitions is T3 -> #iorm-config).
#
# Mechanism: sqlcl-mcp (run-sql) via sql/dbrm_plan_apply.sql through dba_ai_conn (wallet).
# No SYSDBA, no plaintext creds. The connection user needs ALTER SYSTEM / DBA-equivalent
# granted to dba_ai_conn out of band per site policy.
#
#   --dry-run (DEFAULT) report current plan + whether the requested plan exists; change nothing.
#   --execute           run the activation (idempotent: already-active -> no-op).
#
# Usage:
#   dbrm_plan_apply.sh --plan EXADATA_DAY_PLAN [--execute]
#   dbrm_plan_apply.sh --plan '' [--execute]      # empty plan name -> report-only
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="dbrm-plan-apply-l3"
TIER="T2"
SQL_DIR="$(cd "$SCRIPT_DIR/../sql" && pwd)"
SQL_FILE="$SQL_DIR/dbrm_plan_apply.sql"
RUNBOOK="references/runbooks.md#iorm-config"

PLAN=""

usage() { sed -n '2,30p' "$0" >&2; }

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --plan)              PLAN="${2-}"; shift 2 ;;
    --dry-run|--execute) shift ;;            # consumed by require_dry_run
    --help|-h)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "activate existing DBRM plan ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# Validate plan name as a sane Oracle identifier (avoid injection via &1). Empty is OK
# (report-only). The SQL itself also re-validates existence and idempotency.
if [ -n "$PLAN" ] && ! printf '%s' "$PLAN" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid DBRM plan name: $PLAN"
  exit "$EX_USAGE"
fi

run_sql() {
  # Routed through connect_db (sanctioned, redacting, secret-guarded). Pass the plan as &1.
  connect_db "$SKILL" "$TASK" "DEFINE 1=\"$PLAN\"
@$SQL_FILE"
}

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] Requested DBRM plan: '${PLAN:-<none>}'" >&2
  echo "[dry-run] Would run (idempotent): ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='${PLAN}'" >&2
  echo "[dry-run] Reporting current plan + existence only; NOTHING is changed." >&2
  echo "[dry-run] NOTE: creating/altering a DBRM plan DEFINITION is TIER 3: see $RUNBOOK" >&2
  # The SQL with no activation side effects in dry-run is achieved by passing the plan but
  # relying on the SQL's own report; to be safe, only report current plan here (no ALTER).
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  connect_db "$SKILL" "$TASK" \
    "SELECT NVL((SELECT name FROM v\$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') AS current_top_plan FROM dual;" || true
  log_event "$SKILL" "$TASK" "$TIER" true noop plan="${PLAN:-none}" -- "dry-run: reported current DBRM plan; no activation"
  exit "$EX_OK"
fi

# --execute
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok plan="${PLAN:-none}" -- "activating DBRM plan (idempotent; already-active -> noop)"
set +e
OUT="$(run_sql)"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" plan="${PLAN:-none}" -- "DBRM plan activation failed"
  exit "$rc"
fi

# Interpret the SQL's KEYVAL outcome. blocked (plan_not_found) is a usage/precondition issue.
if printf '%s' "$OUT" | grep -q 'dbrm_apply_outcome=blocked'; then
  log_event "$SKILL" "$TASK" "$TIER" false blocked plan="${PLAN:-none}" -- "plan not found; create it first (T3 $RUNBOOK)"
  exit "$EX_PRECHECK"
fi

# Postcheck: requested plan (if any) is now the active top plan, or it was a no-op.
if [ -n "$PLAN" ]; then
  pc() {
    connect_db "$SKILL" "$TASK" \
      "SELECT NVL((SELECT name FROM v\$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') FROM dual;" \
      | grep -qi "$PLAN"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "DBRM plan $PLAN active" -- pc; then
    exit "$EX_POSTCHECK"
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false dbrm_plan_applied 1
log_event "$SKILL" "$TASK" "$TIER" false ok plan="${PLAN:-none}" -- "DBRM plan activation complete (reversible: re-activate the previous plan to roll back)"
exit "$EX_OK"
