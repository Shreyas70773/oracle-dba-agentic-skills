#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | manual optimizer statistics gather ; --dry-run default ; --execute to act
#
# Manual DBMS_STATS gather (SCHEMA or TABLE) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. THIS WRAPPER is the only sanctioned entry point —
# never @ sql/gather_stats.sql directly (that bypasses the gates below).
#
# Mutates optimizer statistics only (no application data). REVERSIBLE: the prior
# stats are retained in the stats history and can be restored —
#   EXEC DBMS_STATS.RESTORE_SCHEMA_STATS('<owner>', <as_of_timestamp>);
#   EXEC DBMS_STATS.RESTORE_TABLE_STATS('<owner>','<table>', <as_of_timestamp>);
# (see references/runbooks.md#optimizer-param-tuning for the rollback procedure).
#
# Re-gathering stats can change execution plans across a whole schema, so this is
# gated at T2: --dry-run is the DEFAULT (previews scope/owner/table and exits noop);
# --execute is required to actually gather.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Structured logs to /var/log/oracle-dba/performance-tuning/.
#
# Usage:
#   gather_stats.sh --scope SCHEMA --owner SALES [--est AUTO_SAMPLE_SIZE|N] [--cascade TRUE|FALSE] [--degree AUTO_DEGREE|N] [--execute]
#   gather_stats.sh --scope TABLE  --owner SALES --table ORDERS [...] [--execute]
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck).

set -euo pipefail

SKILL="performance-tuning"
TASK="gather-stats"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
SQL_FILE="$SQL_DIR/gather_stats.sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
SCOPE=""
OWNER=""
TABLE=""
EST="AUTO_SAMPLE_SIZE"
CASCADE="TRUE"
DEGREE="AUTO_DEGREE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --scope)   SCOPE="${2:?value required}"; shift 2 ;;
    --owner)   OWNER="${2:?value required}"; shift 2 ;;
    --table)   TABLE="${2:?value required}"; shift 2 ;;
    --est)     EST="${2:?value required}"; shift 2 ;;
    --cascade) CASCADE="${2:?value required}"; shift 2 ;;
    --degree)  DEGREE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

SCOPE="$(printf '%s' "$SCOPE" | tr '[:lower:]' '[:upper:]')"
print_banner "$TIER" "REVERSIBLE" "gather stats scope=$SCOPE owner=$OWNER table=${TABLE:-(n/a)} ; --dry-run default ; --execute to act"

# Validate identifiers (no injection via DEFINE).
ident_ok() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
case "$SCOPE" in SCHEMA|TABLE) : ;; *) echo "ERROR: --scope must be SCHEMA or TABLE." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid scope"; exit "$EX_USAGE" ;; esac
if [ -z "$OWNER" ] || ! ident_ok "$OWNER"; then
  echo "ERROR: --owner <SCHEMA> required and must be a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid owner"; exit "$EX_USAGE"
fi
if [ "$SCOPE" = "TABLE" ]; then
  if [ -z "$TABLE" ] || ! ident_ok "$TABLE"; then
    echo "ERROR: --table <TABLE> required (valid identifier) when --scope TABLE." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid table"; exit "$EX_USAGE"
  fi
fi
case "$CASCADE" in TRUE|FALSE|true|false) : ;; *) echo "ERROR: --cascade must be TRUE or FALSE." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid cascade"; exit "$EX_USAGE" ;; esac
case "$EST"    in AUTO_SAMPLE_SIZE) : ;; ''|*[!0-9]*) echo "ERROR: --est must be AUTO_SAMPLE_SIZE or an integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid est"; exit "$EX_USAGE" ;; esac
case "$DEGREE" in AUTO_DEGREE) : ;; ''|*[!0-9]*) echo "ERROR: --degree must be AUTO_DEGREE or an integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid degree"; exit "$EX_USAGE" ;; esac

[ -f "$SQL_FILE" ] || { echo "ERROR: missing SQL: $SQL_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_GENERAL" -- "missing SQL $SQL_FILE"; exit "$EX_GENERAL"; }

require_dry_run "${ORIG_ARGS[@]}"

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ----------------------------- DRY-RUN (default) ---------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$SCOPE" = "SCHEMA" ]; then
    echo "[dry-run] WOULD gather SCHEMA stats: DBMS_STATS.GATHER_SCHEMA_STATS(ownname=>'$OWNER', estimate_percent=>$EST, degree=>$DEGREE, cascade=>$CASCADE, options=>'GATHER AUTO')" >&2
  else
    echo "[dry-run] WOULD gather TABLE stats: DBMS_STATS.GATHER_TABLE_STATS(ownname=>'$OWNER', tabname=>'$TABLE', estimate_percent=>$EST, degree=>$DEGREE, cascade=>$CASCADE)" >&2
  fi
  echo "[dry-run] this can change execution plans for the scope. Re-run with --execute to gather." >&2
  echo "[dry-run] rollback after execute: DBMS_STATS.RESTORE_*_STATS (see runbook)." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop scope="$SCOPE" owner="$OWNER" table="${TABLE:-NA}" -- "dry-run preview; --execute to gather"
  exit "$EX_OK"
fi

# ----------------------------- EXECUTE -------------------------------------
# Precheck: dba_ai_conn reachable.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok scope="$SCOPE" owner="$OWNER" table="${TABLE:-NA}" -- "gathering optimizer statistics"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "DEFINE STAT_SCOPE=$SCOPE
DEFINE STAT_OWNER=$OWNER
DEFINE STAT_TABLE=${TABLE:-~NONE~}
DEFINE STAT_ESTPCT=$EST
DEFINE STAT_CASCADE=$CASCADE
DEFINE STAT_DEGREE=$DEGREE
@$SQL_FILE")"
rc=$?
set -e
printf '%s\n' "$REPORT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" scope="$SCOPE" owner="$OWNER" -- "gather_stats.sql failed"
  exit "$rc"
fi

# Postcheck: LAST_ANALYZED is recent (within last day) for the scope.
gs_postcheck() {
  local pred
  if [ "$SCOPE" = "TABLE" ]; then
    pred="table_name = UPPER('$TABLE')"
  else
    pred="1=1"
  fi
  connect_db "$SKILL" "$TASK" "SET HEADING OFF
SET FEEDBACK OFF
SET PAGESIZE 0
SELECT CASE WHEN MAX(last_analyzed) > SYSDATE - 1 THEN 'FRESH' ELSE 'STALE' END
FROM dba_tab_statistics
WHERE owner = UPPER('$OWNER') AND object_type='TABLE' AND $pred;" \
    | grep -qi 'FRESH'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "LAST_ANALYZED advanced for $OWNER ${TABLE:-(schema)}" -- gs_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok scope="$SCOPE" owner="$OWNER" table="${TABLE:-NA}" -- "statistics gathered; freshness verified"
exit "$EX_OK"
