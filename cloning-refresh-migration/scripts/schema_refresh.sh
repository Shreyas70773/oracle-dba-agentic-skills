#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Schema-level refresh via Data Pump import (impdp) for Oracle 19c & 23ai, EE.
#
# What it does:
#   * Validates the Data Pump DIRECTORY + reports the target-schema footprint
#     (read-only SQL via dba_ai_conn): sql/schema_refresh_precheck.sql.
#   * Builds an impdp PARFILE and refreshes one or more schemas from a dump set,
#     optionally REMAPping source->target schemas/tablespaces.
#   * TABLE_EXISTS_ACTION default REPLACE so a re-run cleanly overwrites the schema
#     (this is the "refresh non-prod from a prod export" pattern).
#   * Idempotent: a completed import of the same job name is detected as a no-op.
#   * Dry-run is DEFAULT: prints the parfile + impdp command, changes nothing.
#
# Credentials: impdp connects as `impdp /@<wallet_alias>` (external password store).
#   NEVER user/password on argv. Default alias dba_ai_conn; override --connect-alias
#   with another WALLET alias only.
#
# Usage:
#   schema_refresh.sh --directory DATA_PUMP_DIR --dumpfile hr_prod.dmp --schemas HR [options]
#   schema_refresh.sh --directory DPDIR --dumpfile sales_%U.dmp --schemas SALES \
#       --remap-schema SALES_PROD:SALES_TEST --remap-tablespace PROD_TS:TEST_TS --execute
#
# Options:
#   --directory NAME            Oracle DIRECTORY object (required)
#   --dumpfile NAME             dump file spec, %U allowed (required)
#   --schemas CSV               target schema list to refresh (required)
#   --remap-schema SRC:TGT[,..] REMAP_SCHEMA pairs (optional)
#   --remap-tablespace SRC:TGT  REMAP_TABLESPACE pairs (optional)
#   --table-exists-action OPT   SKIP|APPEND|TRUNCATE|REPLACE (default REPLACE)
#   --job-name NAME             impdp JOB_NAME (default dp_imp_<schemas>_<date>)
#   --parallel N                PARALLEL degree (default 1)
#   --connect-alias NAME        wallet TNS alias for impdp (default dba_ai_conn)
#   --execute / --dry-run       act / preview (preview is default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="cloning"
TASK="schema-refresh"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "schema Data Pump refresh ; --dry-run default ; --execute to act"

usage() { sed -n '2,47p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

DIRECTORY=""
DUMPFILE=""
SCHEMAS=""
REMAP_SCHEMA=""
REMAP_TS=""
TEA="REPLACE"
JOB_NAME=""
PARALLEL="1"
CONNECT_ALIAS="$ODB_CONN_NAME"
DATESTAMP="$(date -u +%Y%m%d)"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --directory)            DIRECTORY="${2:?}"; shift 2 ;;
    --dumpfile)             DUMPFILE="${2:?}"; shift 2 ;;
    --schemas)              SCHEMAS="${2:?}"; shift 2 ;;
    --remap-schema)         REMAP_SCHEMA="${2:?}"; shift 2 ;;
    --remap-tablespace)     REMAP_TS="${2:?}"; shift 2 ;;
    --table-exists-action)  TEA="${2:?}"; shift 2 ;;
    --job-name)             JOB_NAME="${2:?}"; shift 2 ;;
    --parallel)             PARALLEL="${2:?}"; shift 2 ;;
    --connect-alias)        CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run)    shift ;;
    -h|--help)              usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
for req in DIRECTORY:--directory DUMPFILE:--dumpfile SCHEMAS:--schemas; do
  var="${req%%:*}"; flag="${req##*:}"
  if [ -z "${!var}" ]; then
    echo "ERROR: $flag is required." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing $flag"
    exit "$EX_USAGE"
  fi
done
case "$TEA" in
  SKIP|APPEND|TRUNCATE|REPLACE) : ;;
  *) echo "ERROR: --table-exists-action must be SKIP|APPEND|TRUNCATE|REPLACE." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad TEA"
     exit "$EX_USAGE" ;;
esac
case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac

SCHEMA_TAG="$(printf '%s' "$SCHEMAS" | tr ',' '_' | tr -cd 'A-Za-z0-9_')"
[ -z "$JOB_NAME" ] && JOB_NAME="dp_imp_${SCHEMA_TAG}_${DATESTAMP}"

PARFILE="$(mktemp -t dpimp_par.XXXXXX)"
trap 'rm -f "$PARFILE"' EXIT
{
  echo "DIRECTORY=$DIRECTORY"
  echo "DUMPFILE=$DUMPFILE"
  echo "LOGFILE=${JOB_NAME}.implog"
  echo "JOB_NAME=$JOB_NAME"
  echo "PARALLEL=$PARALLEL"
  echo "SCHEMAS=$SCHEMAS"
  echo "TABLE_EXISTS_ACTION=$TEA"
  # REMAP pairs are SRC:TGT in CLI; impdp wants SRC:TGT too, comma-separated.
  if [ -n "$REMAP_SCHEMA" ]; then
    IFS=',' read -ra _rs <<< "$REMAP_SCHEMA"
    for p in "${_rs[@]}"; do echo "REMAP_SCHEMA=$p"; done
  fi
  if [ -n "$REMAP_TS" ]; then
    IFS=',' read -ra _rt <<< "$REMAP_TS"
    for p in "${_rt[@]}"; do echo "REMAP_TABLESPACE=$p"; done
  fi
  echo "LOGTIME=ALL"
} > "$PARFILE"

IMPDP_CMD="impdp /@${CONNECT_ALIAS} PARFILE=${PARFILE}"

# ---- idempotency: a COMPLETED job of this name already? ----
JOB_STATE="$(connect_db "$SKILL" "$TASK" \
  "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT NVL(MAX(state),'ABSENT') FROM dba_datapump_jobs WHERE UPPER(job_name)=UPPER('$JOB_NAME');" \
  2>/dev/null | grep -Eo 'COMPLETED|EXECUTING|DEFINING|NOT RUNNING|STOP PENDING|ABSENT' | head -n1 || true)"
if [ "$JOB_STATE" = "COMPLETED" ]; then
  echo "[noop] impdp job $JOB_NAME already COMPLETED; nothing to do." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop job="$JOB_NAME" -- "import already completed; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] impdp PARFILE that WOULD be used -----" >&2
  cat "$PARFILE" >&2
  echo "----- [dry-run] command -----" >&2
  echo "$IMPDP_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop dir="$DIRECTORY" job="$JOB_NAME" schemas="$SCHEMAS" tea="$TEA" -- "dry-run preview; --execute to run import"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
sr_precheck() { connect_db "$SKILL" "$TASK" \
  "DEFINE DP_DIR=$DIRECTORY
DEFINE TGT_SCHEMAS=$SCHEMAS
@$SQL_DIR/schema_refresh_precheck.sql"; }
if ! precheck "$SKILL" "$TASK" "$TIER" "directory $DIRECTORY exists" -- sr_precheck; then
  exit "$EX_PRECHECK"
fi

if ! command -v impdp >/dev/null 2>&1; then
  echo "ERROR: impdp not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "impdp binary missing"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok dir="$DIRECTORY" job="$JOB_NAME" schemas="$SCHEMAS" tea="$TEA" -- "starting schema refresh import"

set +e
IMP_OUT="$(impdp /@"${CONNECT_ALIAS}" PARFILE="$PARFILE" 2>&1)"
IMP_RC=$?
set -e
printf '%s\n' "$IMP_OUT" | _odb_redact >&2

# impdp returns rc=5 for "completed with warnings"; treat 0 and 5 as proceed-to-postcheck.
if [ "$IMP_RC" -ne 0 ] && [ "$IMP_RC" -ne 5 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$IMP_RC" job="$JOB_NAME" -- "impdp failed"
  exit "$EX_GENERAL"
fi

sr_postcheck() { connect_db "$SKILL" "$TASK" \
  "VARIABLE dp_job VARCHAR2(128)
EXEC :dp_job := '$JOB_NAME';
@$SQL_DIR/datapump_job_status.sql"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "import job $JOB_NAME terminal/clean" -- sr_postcheck; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" job="$JOB_NAME" -- "import postcheck: job not terminal"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false import_rc "$IMP_RC"
log_event "$SKILL" "$TASK" "$TIER" false ok job="$JOB_NAME" schemas="$SCHEMAS" -- "schema refresh completed"
exit "$EX_OK"
