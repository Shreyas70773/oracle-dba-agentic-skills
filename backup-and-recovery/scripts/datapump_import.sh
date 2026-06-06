#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data Pump import for Oracle 19c & 23ai, EE, single_instance / Data Guard.
#
# !!! OVERWRITE RISK !!!
#   Import can MODIFY or OVERWRITE existing objects/data depending on
#   TABLE_EXISTS_ACTION. This wrapper:
#     * defaults to --dry-run (preview only) like all T2+ scripts;
#     * defaults TABLE_EXISTS_ACTION=SKIP (the SAFEST option: never touches an
#       existing table) and prints a LOUD warning whenever a more destructive
#       action (APPEND / TRUNCATE / REPLACE) is requested;
#     * for TRUNCATE / REPLACE additionally requires the explicit
#       --confirm-overwrite flag on top of --execute.
#   There is NO automatic undo for an import that overwrote data; recover from the
#   pre-import backup or a guaranteed restore point. (See references/runbooks.md.)
#
# Credentials: impdp connects via the wallet TNS alias (default dba_ai_conn).
#   NEVER user/password on argv. impdp is invoked as `impdp /@<alias> ...`.
#
# Usage:
#   datapump_import.sh --directory DATA_PUMP_DIR --dumpfile exp.dmp [options]
#
# Options:
#   --directory NAME          Oracle DIRECTORY object (required)
#   --dumpfile NAME[,NAME..]  dump file name(s) or %U pattern (required)
#   --mode schemas|full|tables   (default schemas)
#   --schemas CSV             schema filter (for --mode schemas)
#   --tables CSV              table filter owner.table,... (for --mode tables)
#   --content ALL|DATA_ONLY|METADATA_ONLY   (default ALL)
#   --table-exists-action SKIP|APPEND|TRUNCATE|REPLACE  (default SKIP)
#   --remap-schema FROM:TO    remap a schema (repeatable via CSV FROM1:TO1,FROM2:TO2)
#   --remap-tablespace FROM:TO  remap a tablespace (CSV-repeatable)
#   --job-name NAME           Data Pump job name (default dp_imp_<date>)
#   --parallel N              PARALLEL degree (default 1)
#   --confirm-overwrite       REQUIRED for TRUNCATE/REPLACE table-exists-action
#   --connect-alias NAME      wallet TNS alias for impdp (default dba_ai_conn)
#   --execute                 actually run (otherwise dry-run preview only)
#   --dry-run                 force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="backup"
TASK="datapump-import"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "Data Pump IMPORT (overwrite risk) ; --dry-run default ; --execute to act"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

# ---- defaults (SAFE) ----
DIRECTORY=""
DUMPFILE=""
MODE="schemas"
SCHEMAS=""
TABLES=""
CONTENT="ALL"
TEA="SKIP"                 # SKIP = never modify an existing table
REMAP_SCHEMA=""
REMAP_TABLESPACE=""
JOB_NAME=""
PARALLEL="1"
CONFIRM_OVERWRITE="no"
CONNECT_ALIAS="$ODB_CONN_NAME"
DATESTAMP="$(date -u +%Y%m%d)"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --directory)            DIRECTORY="${2:?}"; shift 2 ;;
    --dumpfile)             DUMPFILE="${2:?}"; shift 2 ;;
    --mode)                 MODE="${2:?}"; shift 2 ;;
    --schemas)              SCHEMAS="${2:?}"; shift 2 ;;
    --tables)               TABLES="${2:?}"; shift 2 ;;
    --content)              CONTENT="${2:?}"; shift 2 ;;
    --table-exists-action)  TEA="$(printf '%s' "${2:?}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --remap-schema)         REMAP_SCHEMA="${2:?}"; shift 2 ;;
    --remap-tablespace)     REMAP_TABLESPACE="${2:?}"; shift 2 ;;
    --job-name)             JOB_NAME="${2:?}"; shift 2 ;;
    --parallel)             PARALLEL="${2:?}"; shift 2 ;;
    --confirm-overwrite)    CONFIRM_OVERWRITE="yes"; shift ;;
    --connect-alias)        CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run)    shift ;;
    -h|--help)              usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate args ----
if [ -z "$DIRECTORY" ] || [ -z "$DUMPFILE" ]; then
  echo "ERROR: --directory and --dumpfile are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --directory/--dumpfile"
  exit "$EX_USAGE"
fi
case "$MODE" in schemas|full|tables) : ;; *)
  echo "ERROR: --mode must be schemas|full|tables." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad mode '$MODE'"
  exit "$EX_USAGE" ;;
esac
case "$CONTENT" in ALL|DATA_ONLY|METADATA_ONLY) : ;; *)
  echo "ERROR: --content must be ALL|DATA_ONLY|METADATA_ONLY." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad content '$CONTENT'"
  exit "$EX_USAGE" ;;
esac
case "$TEA" in SKIP|APPEND|TRUNCATE|REPLACE) : ;; *)
  echo "ERROR: --table-exists-action must be SKIP|APPEND|TRUNCATE|REPLACE." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad table_exists_action '$TEA'"
  exit "$EX_USAGE" ;;
esac
case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac

[ -z "$JOB_NAME" ] && JOB_NAME="dp_imp_${DATESTAMP}"

# ---- overwrite-risk gating ----
OVERWRITE_RISK="no"
case "$TEA" in
  TRUNCATE|REPLACE)
    OVERWRITE_RISK="destructive"
    echo "********************************************************************************" >&2
    echo "WARNING: TABLE_EXISTS_ACTION=$TEA can DESTROY existing data in target tables." >&2
    echo "         TRUNCATE empties matching tables; REPLACE drops+recreates them." >&2
    echo "         There is NO automatic undo. Ensure a backup / guaranteed restore point" >&2
    echo "         exists first (see references/runbooks.md)." >&2
    echo "********************************************************************************" >&2
    ;;
  APPEND)
    OVERWRITE_RISK="additive"
    echo "WARNING: TABLE_EXISTS_ACTION=APPEND will ADD rows to existing tables (possible duplicates)." >&2
    ;;
  SKIP)
    : ;;  # safe
esac

# TRUNCATE/REPLACE require an explicit extra confirmation flag, even with --execute.
if [ "$OVERWRITE_RISK" = "destructive" ] && [ "$CONFIRM_OVERWRITE" != "yes" ]; then
  echo "ERROR: TABLE_EXISTS_ACTION=$TEA requires --confirm-overwrite in addition to --execute." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" blocked code="$EX_USAGE" tea="$TEA" -- "destructive import blocked: --confirm-overwrite missing"
  exit "$EX_USAGE"
fi

# ---- build PARFILE ----
PARFILE="$(mktemp -t dpimp_par.XXXXXX)"
trap 'rm -f "$PARFILE"' EXIT
{
  echo "DIRECTORY=$DIRECTORY"
  echo "DUMPFILE=$DUMPFILE"
  echo "LOGFILE=${JOB_NAME}.implog"
  echo "JOB_NAME=$JOB_NAME"
  echo "PARALLEL=$PARALLEL"
  echo "CONTENT=$CONTENT"
  echo "TABLE_EXISTS_ACTION=$TEA"
  echo "LOGTIME=ALL"
  case "$MODE" in
    schemas) [ -n "$SCHEMAS" ] && echo "SCHEMAS=$SCHEMAS" ;;
    full)    echo "FULL=YES" ;;
    tables)  [ -n "$TABLES" ] && echo "TABLES=$TABLES" ;;
  esac
  if [ -n "$REMAP_SCHEMA" ]; then
    IFS=',' read -ra _rs <<< "$REMAP_SCHEMA"
    for pair in "${_rs[@]}"; do echo "REMAP_SCHEMA=${pair/:/:}"; done
  fi
  if [ -n "$REMAP_TABLESPACE" ]; then
    IFS=',' read -ra _rt <<< "$REMAP_TABLESPACE"
    for pair in "${_rt[@]}"; do echo "REMAP_TABLESPACE=${pair/:/:}"; done
  fi
} > "$PARFILE"

IMPDP_CMD="impdp /@${CONNECT_ALIAS} PARFILE=${PARFILE}"

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] impdp PARFILE that WOULD be used -----" >&2
  cat "$PARFILE" >&2
  echo "----- [dry-run] command -----" >&2
  echo "$IMPDP_CMD" >&2
  echo "----- [dry-run] overwrite-risk classification: $OVERWRITE_RISK (table_exists_action=$TEA) -----" >&2
  echo "(Tip: add SQLFILE=preview.sql to a manual impdp run to materialize DDL without importing.)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop mode="$MODE" dir="$DIRECTORY" dump="$DUMPFILE" \
    content="$CONTENT" tea="$TEA" risk="$OVERWRITE_RISK" -- "dry-run preview; --execute to run import"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck: DIRECTORY exists & visible. Routed through connect_db (the sanctioned,
# redacting, secret-guarded helper) rather than re-spawning sqlcl. The validate
# SQL raises ERR_PRECHECK (exit 3) -> connect_db returns non-zero.
dp_import_precheck() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE DP_DIR=$DIRECTORY
@$SQL_DIR/datapump_validate_directory.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "directory $DIRECTORY exists" -- dp_import_precheck; then
  exit "$EX_PRECHECK"
fi

if ! command -v impdp >/dev/null 2>&1; then
  echo "ERROR: impdp not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "impdp binary missing"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" dir="$DIRECTORY" dump="$DUMPFILE" \
  content="$CONTENT" tea="$TEA" risk="$OVERWRITE_RISK" job="$JOB_NAME" -- "starting Data Pump import"

set +e
IMP_OUT="$(impdp /@"${CONNECT_ALIAS}" PARFILE="$PARFILE" 2>&1)"
IMP_RC=$?
set -e
printf '%s\n' "$IMP_OUT" | _odb_redact >&2

# impdp returns rc=5 for "completed with warnings" (e.g. SKIP on existing objects);
# treat 0 and 5 as success, anything else as failure.
if [ "$IMP_RC" -ne 0 ] && [ "$IMP_RC" -ne 5 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$IMP_RC" job="$JOB_NAME" -- "impdp failed"
  exit "$EX_GENERAL"
fi

# Postcheck: assert THIS job (by JOB_NAME) reached a terminal/clean state. The
# status SQL raises ERR_POSTCHECK (exit 7) if the named job survives in a
# non-terminal state (not COMPLETED). Routed through connect_db (sourced helper).
dp_import_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "VARIABLE dp_job VARCHAR2(128)
EXEC :dp_job := '$JOB_NAME';
@$SQL_DIR/datapump_export_status.sql"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "import job $JOB_NAME completed (terminal state)" -- dp_import_postcheck; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" job="$JOB_NAME" -- "import postcheck: job not in terminal/clean state"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false import_rc "$IMP_RC"
log_event "$SKILL" "$TASK" "$TIER" false ok job="$JOB_NAME" rc="$IMP_RC" tea="$TEA" -- "Data Pump import completed"
exit "$EX_OK"
