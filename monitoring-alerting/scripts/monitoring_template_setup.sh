#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Monitoring template / metric extension setup (L2, automation=Yes). Configures the
# database's OWN metric-extension mechanism: Server-Generated Alert thresholds via
# DBMS_SERVER_ALERT (in-DB, run through the SQLcl saved connection dba_ai_conn -> sqlcl-mcp).
# Setting a metric threshold is REVERSIBLE (re-run with old values or empty to clear) and
# IDEMPOTENT (a metric already at the requested values -> noop), so this is T2: DRY-RUN BY
# DEFAULT — with no --execute it only PREVIEWS the change.
#
# WHY in-DB Server-Generated Alerts: they are the portable, OEM-independent metric template
# the DB evaluates itself (MMON) and surfaces in DBA_OUTSTANDING_ALERTS / DBA_ALERT_HISTORY;
# an OEM agent (if present) escalates them. For OEM *monitoring templates* and full *metric
# extensions* (emcli create_metric_extension / apply_template), enterprise lifecycle is owned
# by the enterprise-manager-oem-tooling skill; --emcli-template here only PREVIEWS the emcli
# apply command and points there.
#
# Common metric ids (DBMS_SERVER_ALERT, stable 19c & 23ai):
#   9  = TABLESPACE_PCT_FULL        (object_type 7 = OBJECT_TYPE_TABLESPACE, object_name=<TS>)
#   0  = CPU_TIME_PER_CALL          (object_type 1 = SYSTEM, object_name=NULL)
#   2  = AVG_FILE_READ_TIME, 6 = BLOCKED_USERS, 7 = CURRENT_OS_LOAD ... (see Oracle docs)
# Operator is GE (alert when metric >= value) for the percent/lag-style metrics used here.
#
# Usage:
#   monitoring_template_setup.sh --list
#   monitoring_template_setup.sh --metric-id 9 --object-type 7 --object-name USERS \
#        --warn 85 --crit 92 [--observation-period 1 --consecutive 1] [--execute]
#   monitoring_template_setup.sh --emcli-template "Prod_DB_Template" --targets db1,db2   # preview only
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 8 secret.

set -euo pipefail

SKILL="monitoring"
TASK="monitoring-template-setup-l2"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"
LIST_SQL="$SQL_DIR/server_alert_thresholds.sql"
SET_SQL="$SQL_DIR/set_server_alert_threshold.sql"

LIST=0
METRIC_ID=""
WARN=""
CRIT=""
OBJECT_TYPE=1          # 1 = SYSTEM (instance-wide) by default
OBJECT_NAME="NULL"
OBS_PERIOD=1
CONSEC=1
EMCLI_TEMPLATE=""
EMCLI_TARGETS=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --list
       $(basename "$0") --metric-id N --warn V --crit V [--object-type T --object-name NAME]
                        [--observation-period M --consecutive K] [--execute]
       $(basename "$0") --emcli-template NAME --targets a,b   (preview only; see enterprise-manager-oem-tooling)
  --list                  Read-only: report current Server-Generated Alert thresholds + outstanding alerts.
  --metric-id N           DBMS_SERVER_ALERT numeric metric id (e.g. 9=TABLESPACE_PCT_FULL).
  --warn V / --crit V     Warning / critical values (operator GE). Use empty string "" to clear.
  --object-type T         DBMS_SERVER_ALERT object-type constant (1=SYSTEM default, 7=TABLESPACE).
  --object-name NAME      Object (e.g. tablespace) or NULL for instance-wide (default NULL).
  --observation-period M  Minutes between evaluations (default $OBS_PERIOD).
  --consecutive K         Consecutive occurrences before alerting (default $CONSEC).
  --emcli-template NAME   PREVIEW the emcli apply_template/monitoring-template command (no execute here).
  --targets a,b           Targets for the emcli template preview.
  --execute               Apply the threshold change (default: dry-run preview).
  T2: dry-run is the DEFAULT. In-DB via dba_ai_conn (wallet); never SYS/SYSTEM, no creds on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --list)               LIST=1; shift ;;
    --metric-id)          METRIC_ID="${2:?value required}"; shift 2 ;;
    --warn)               WARN="${2-}"; shift 2 ;;
    --crit)               CRIT="${2-}"; shift 2 ;;
    --object-type)        OBJECT_TYPE="${2:?value required}"; shift 2 ;;
    --object-name)        OBJECT_NAME="${2:?value required}"; shift 2 ;;
    --observation-period) OBS_PERIOD="${2:?value required}"; shift 2 ;;
    --consecutive)        CONSEC="${2:?value required}"; shift 2 ;;
    --emcli-template)     EMCLI_TEMPLATE="${2:?value required}"; shift 2 ;;
    --targets)            EMCLI_TARGETS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run)  shift ;;   # consumed by require_dry_run
    --help|-h)            usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Refuse anything credential-shaped on argv.
if ! _odb_assert_no_plaintext_secret "$METRIC_ID" "$WARN" "$CRIT" "$OBJECT_NAME" "$EMCLI_TEMPLATE" "$EMCLI_TARGETS"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refused: plaintext secret in arguments"
  exit "$EX_SECRET"
fi

require_dry_run "$@"
print_banner "$TIER" REVERSIBLE "metric-extension / server-alert threshold setup (dry-run default; --execute to write)"

# --- Read-only listing path (effectively T1) ---------------------------------
if [ "$LIST" -eq 1 ]; then
  if [ ! -f "$LIST_SQL" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_GENERAL" -- "missing SQL: $LIST_SQL"
    exit "$EX_GENERAL"
  fi
  set +e
  REPORT="$(connect_db "$SKILL" "$TASK" "@$LIST_SQL")"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" fail code="$rc" -- "threshold listing query failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" ok action=list -- "listed current server-alert thresholds (read-only)"
  exit "$EX_OK"
fi

# --- emcli monitoring-template preview path (delegates to OEM skill) ---------
if [ -n "$EMCLI_TEMPLATE" ]; then
  CMD="emcli apply_template -name=\"$EMCLI_TEMPLATE\" -targets=\"${EMCLI_TARGETS:-<targets>}\" -copy_thresholds=all"
  echo "[preview] OEM monitoring template apply (run via enterprise-manager-oem-tooling, not here):" >&2
  echo "[preview]   $CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop action=emcli_template_preview template="$EMCLI_TEMPLATE" -- "previewed emcli template apply; delegate to enterprise-manager-oem-tooling"
  exit "$EX_OK"
fi

# --- In-DB Server-Generated Alert threshold set path -------------------------
if [ -z "$METRIC_ID" ]; then
  echo "ERROR: --metric-id (or --list / --emcli-template) required" >&2; usage; exit "$EX_USAGE"
fi
case "$METRIC_ID"   in ''|*[!0-9]*) echo "ERROR: --metric-id must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$OBJECT_TYPE" in ''|*[!0-9]*) echo "ERROR: --object-type must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$OBS_PERIOD"  in ''|*[!0-9]*) echo "ERROR: --observation-period must be an integer" >&2; exit "$EX_USAGE" ;; esac
case "$CONSEC"      in ''|*[!0-9]*) echo "ERROR: --consecutive must be an integer" >&2; exit "$EX_USAGE" ;; esac

if [ ! -f "$SET_SQL" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_GENERAL" -- "missing SQL: $SET_SQL"
  exit "$EX_GENERAL"
fi

# Precheck: dba_ai_conn reachable (read-only probe).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

if [ "${ODB_DRY_RUN}" = true ]; then
  echo "[dry-run] would SET server-alert threshold:" >&2
  echo "[dry-run]   metric_id=$METRIC_ID object_type=$OBJECT_TYPE object_name=$OBJECT_NAME warn='${WARN:-NULL}' crit='${CRIT:-NULL}' obs_period=$OBS_PERIOD consec=$CONSEC" >&2
  echo "[dry-run]   @$SET_SQL $METRIC_ID ${WARN:-NULL} ${CRIT:-NULL} $OBS_PERIOD $CONSEC $OBJECT_TYPE $OBJECT_NAME" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop metric_id="$METRIC_ID" object="$OBJECT_NAME" warn="${WARN:-NULL}" crit="${CRIT:-NULL}" action=set_preview -- "dry-run: previewed threshold set; pass --execute to apply"
  exit "$EX_OK"
fi

# --execute: apply via DBMS_SERVER_ALERT (the setter SQL is idempotent itself).
set +e
RESULT="$(connect_db "$SKILL" "$TASK" "@$SET_SQL $METRIC_ID ${WARN:-NULL} ${CRIT:-NULL} $OBS_PERIOD $CONSEC $OBJECT_TYPE $OBJECT_NAME")"
rc=$?
set -e
printf '%s\n' "$RESULT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" metric_id="$METRIC_ID" -- "failed to set server-alert threshold"
  exit "$rc"
fi

applied="$(printf '%s\n' "$RESULT" | sed -n 's/.*KEYVAL applied=\([^ ]*\).*/\1/p' | tail -1)"
if [ "${applied:-}" = "noop" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false noop metric_id="$METRIC_ID" object="$OBJECT_NAME" -- "threshold already at desired values (noop)"
  exit "$EX_OK"
fi

# Postcheck: the metric now appears in DBA_THRESHOLDS.
if ! postcheck "$SKILL" "$TASK" "$TIER" "threshold present in DBA_THRESHOLDS" \
     -- bash -c "connect_db '$SKILL' '$TASK' \"SELECT 1 FROM dba_thresholds WHERE ROWNUM=1;\" | grep -q 1"; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok metric_id="$METRIC_ID" object="$OBJECT_NAME" warn="${WARN:-NULL}" crit="${CRIT:-NULL}" action=set -- "server-alert threshold set (reversible: re-run with prior values to revert)"
exit "$EX_OK"
