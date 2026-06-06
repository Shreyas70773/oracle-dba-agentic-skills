#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | SQL Plan Baseline toggles/loads (DROP is T3 runbook) ; --dry-run default ; --execute to act
#
# Manage SQL Plan Baselines (DBMS_SPM) for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. THIS WRAPPER is the only sanctioned entry point — never @
# sql/baseline_manage.sql directly.
#
# REVERSIBLE actions ONLY: LOAD_CACHE | LOAD_AWR | ENABLE | DISABLE | FIX | UNFIX.
# These are state toggles / additive loads you can flip back. Gated at T2: --dry-run
# is the DEFAULT (previews the action and exits noop); --execute is required to act.
#
# DROP IS NOT SUPPORTED HERE. Dropping a baseline can permanently lose the accepted
# plan = TIER 3 / DESTRUCTIVE. It is approval-token gated in the runbook:
#   references/runbooks.md#baseline-drop
# Passing --action DROP is refused with a pointer to that runbook.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   baseline_manage.sh --action ENABLE|DISABLE|FIX|UNFIX --handle <SQL_HANDLE> [--plan <PLAN|ALL>] [--execute]
#   baseline_manage.sh --action LOAD_CACHE --sqlid <SQL_ID> [--execute]
#   baseline_manage.sh --action LOAD_AWR   --sqlid <SQL_ID> --begin-snap <N> --end-snap <N> [--execute]
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 4 connect, 6 approval(T3 DROP), 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="baseline-manage"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/baseline_manage.sql"
DROP_RUNBOOK="references/runbooks.md#baseline-drop"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
ACTION=""
HANDLE=""
PLAN="ALL"
SQLID=""
BEGIN_SNAP=""
END_SNAP=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)     ACTION="${2:?value required}"; shift 2 ;;
    --handle)     HANDLE="${2:?value required}"; shift 2 ;;
    --plan)       PLAN="${2:?value required}"; shift 2 ;;
    --sqlid)      SQLID="${2:?value required}"; shift 2 ;;
    --begin-snap) BEGIN_SNAP="${2:?value required}"; shift 2 ;;
    --end-snap)   END_SNAP="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

ACTION="$(printf '%s' "$ACTION" | tr '[:lower:]' '[:upper:]')"
print_banner "$TIER" "REVERSIBLE" "baseline action=$ACTION handle=${HANDLE:-(n/a)} ; --dry-run default ; --execute to act"

# Hard refuse DROP: it is T3.
if [ "$ACTION" = "DROP" ]; then
  echo "ERROR: --action DROP is TIER 3 / DESTRUCTIVE and is NOT performed by this T2 wrapper." >&2
  echo "       Dropping a baseline can permanently lose the accepted plan." >&2
  echo "       Follow the approval-token-gated runbook: $DROP_RUNBOOK" >&2
  log_event "$SKILL" "$TASK" T3 "${ODB_DRY_RUN:-true}" blocked code="$EX_APPROVAL" -- "DROP refused at T2; use runbook $DROP_RUNBOOK"
  exit "$EX_APPROVAL"
fi

case "$ACTION" in
  LOAD_CACHE|LOAD_AWR|ENABLE|DISABLE|FIX|UNFIX) : ;;
  *) echo "ERROR: --action must be LOAD_CACHE|LOAD_AWR|ENABLE|DISABLE|FIX|UNFIX (DROP=T3: $DROP_RUNBOOK)." >&2
     log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid action"; exit "$EX_USAGE" ;;
esac

# Per-action argument validation.
ident_ok() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9_$#]{1,128}$'; }
sqlid_ok() { printf '%s' "$1" | grep -Eq '^[0-9a-z]{13}$'; }
case "$ACTION" in
  ENABLE|DISABLE|FIX|UNFIX)
    if [ -z "$HANDLE" ] || ! printf '%s' "$HANDLE" | grep -Eq '^[A-Za-z0-9_]{1,64}$'; then
      echo "ERROR: --handle <SQL_HANDLE> required for $ACTION." >&2
      log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid handle"; exit "$EX_USAGE"
    fi
    if [ "$PLAN" != "ALL" ] && ! ident_ok "$PLAN"; then
      echo "ERROR: --plan must be ALL or a valid plan_name." >&2
      log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid plan"; exit "$EX_USAGE"
    fi ;;
  LOAD_CACHE)
    if [ -z "$SQLID" ] || ! sqlid_ok "$SQLID"; then
      echo "ERROR: --sqlid <13-char sql_id> required for LOAD_CACHE." >&2
      log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid sqlid"; exit "$EX_USAGE"
    fi ;;
  LOAD_AWR)
    if [ -z "$SQLID" ] || ! sqlid_ok "$SQLID"; then
      echo "ERROR: --sqlid <13-char sql_id> required for LOAD_AWR." >&2
      log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid sqlid"; exit "$EX_USAGE"
    fi
    case "$BEGIN_SNAP" in ''|*[!0-9]*) echo "ERROR: --begin-snap <N> required for LOAD_AWR." >&2; exit "$EX_USAGE" ;; esac
    case "$END_SNAP"   in ''|*[!0-9]*) echo "ERROR: --end-snap <N> required for LOAD_AWR." >&2; exit "$EX_USAGE" ;; esac ;;
esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  case "$ACTION" in
    LOAD_CACHE) echo "[dry-run] WOULD DBMS_SPM.LOAD_PLANS_FROM_CURSOR_CACHE(sql_id=>'$SQLID')" >&2 ;;
    LOAD_AWR)   echo "[dry-run] WOULD DBMS_SPM.LOAD_PLANS_FROM_AWR(begin=>$BEGIN_SNAP,end=>$END_SNAP,filter=>sql_id='$SQLID')" >&2 ;;
    *)          echo "[dry-run] WOULD DBMS_SPM.ALTER_SQL_PLAN_BASELINE($ACTION) handle=$HANDLE plan=$PLAN" >&2 ;;
  esac
  echo "[dry-run] reversible toggle/load. Re-run with --execute to apply." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop action="$ACTION" handle="${HANDLE:-NA}" -- "dry-run preview; --execute to apply"
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" handle="${HANDLE:-NA}" -- "applying baseline action"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE SPB_ACTION=$ACTION
DEFINE SPB_SQLHANDLE=${HANDLE:-~NONE~}
DEFINE SPB_PLANNAME=${PLAN:-ALL}
DEFINE SPB_SQLID=${SQLID:-~NONE~}
DEFINE SPB_BEGIN_SNAP=${BEGIN_SNAP:-0}
DEFINE SPB_END_SNAP=${END_SNAP:-0}
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" action="$ACTION" -- "baseline_manage.sql failed"
  exit "$rc"
fi

# Postcheck: SQL completed cleanly (the SQL echoes affected baselines / OK lines).
bm_postcheck() { printf '%s\n' "$REPORT" | grep -Eq 'OK:|NOOP:|baseline_manage.sql complete'; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "baseline action $ACTION applied" -- bm_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" handle="${HANDLE:-NA}" -- "baseline action applied; reversible toggle/load"
exit "$EX_OK"
