#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data archival export (logical) for retention compliance (L3 task; the LOGICAL
# ARCHIVE half is automatable at T2 here, the COMPLIANCE PURGE/ENFORCEMENT half is
# T3 -> references/runbooks.md#data-archival). For Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does:
#   * Builds a Data Pump (expdp) parfile and writes a long-term retention archive
#     of the application data (FULL or SCHEMAS) to a validated DIRECTORY, so the
#     governed data survives the database after decommission. CONSISTENT=now via
#     FLASHBACK_TIME=SYSTIMESTAMP for a point-in-time-clean archive.
#   * Precheck: sql/datapump_validate_directory.sql validates the DIRECTORY object.
#   * Postcheck: sql/datapump_job_status.sql confirms the job reached a terminal/
#     clean state.
#   * Idempotent: if today's archive dump file already exists -> noop (REUSE_DUMPFILES=NO).
#   * Dry-run is DEFAULT: prints the parfile + expdp command, changes nothing.
#
# WHY T2: an export is read-only on the live DB (it only writes a new dump file);
#   it removes nothing. Purging the source per a retention schedule is T3.
#
# Credentials: expdp connects via the wallet TNS alias (default dba_ai_conn) as
#   `expdp /@<alias>`. NEVER user/password on argv (external password store).
#
# Usage:
#   archive_export.sh --directory ARCHIVE_DIR --mode full|schemas [--schemas A,B] [options] --execute
#
# Options:
#   --directory DIR     Data Pump DIRECTORY object (required)
#   --mode full|schemas archive scope (default full)
#   --schemas A,B,C     required when --mode schemas
#   --parallel N        expdp PARALLEL degree (default 1; >1 emits %U dump files)
#   --compression LVL   NONE|METADATA_ONLY|DATA_ONLY|ALL (default METADATA_ONLY; ALL needs ACO)
#   --connect-alias A   wallet TNS alias (default dba_ai_conn)
#   --execute           actually run (otherwise dry-run preview only)
#   --dry-run           force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

set -euo pipefail

SKILL="decommission"
TASK="archive-export"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "logical archival export ; --dry-run default ; --execute to act"

usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
DATESTAMP="$(date -u +%Y%m%d)"
DIRECTORY=""
MODE="full"
SCHEMAS=""
PARALLEL="1"
COMPRESSION="METADATA_ONLY"
CONNECT_ALIAS="$ODB_CONN_NAME"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --directory)     DIRECTORY="${2:?}"; shift 2 ;;
    --mode)          MODE="${2:?}"; shift 2 ;;
    --schemas)       SCHEMAS="${2:?}"; shift 2 ;;
    --parallel)      PARALLEL="${2:?}"; shift 2 ;;
    --compression)   COMPRESSION="${2:?}"; shift 2 ;;
    --connect-alias) CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$DIRECTORY" ]; then
  echo "ERROR: --directory DIR is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --directory"
  exit "$EX_USAGE"
fi
case "$MODE" in full|schemas) : ;; *)
  echo "ERROR: --mode must be full|schemas." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad mode '$MODE'"; exit "$EX_USAGE" ;;
esac
if [ "$MODE" = "schemas" ] && [ -z "$SCHEMAS" ]; then
  echo "ERROR: --mode schemas requires --schemas A,B,C." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "schemas mode without --schemas"
  exit "$EX_USAGE"
fi
case "$COMPRESSION" in NONE|METADATA_ONLY|DATA_ONLY|ALL) : ;; *)
  echo "ERROR: --compression must be NONE|METADATA_ONLY|DATA_ONLY|ALL." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad compression '$COMPRESSION'"; exit "$EX_USAGE" ;;
esac
case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac

JOB_NAME="dp_archive_${MODE}_${DATESTAMP}"
if [ "$PARALLEL" -gt 1 ] 2>/dev/null; then
  DUMPFILE="${JOB_NAME}_%U.dmp"
else
  DUMPFILE="${JOB_NAME}.dmp"
fi
LOGFILE_NAME="${JOB_NAME}.explog"
PARFILE="$(mktemp "${TMPDIR:-/tmp}/dparch_par.XXXXXX")"
trap 'rm -f "$PARFILE"' EXIT

{
  echo "DIRECTORY=$DIRECTORY"
  echo "DUMPFILE=$DUMPFILE"
  echo "LOGFILE=$LOGFILE_NAME"
  echo "JOB_NAME=$JOB_NAME"
  echo "PARALLEL=$PARALLEL"
  echo "COMPRESSION=$COMPRESSION"
  echo "REUSE_DUMPFILES=NO"
  echo "FLASHBACK_TIME=SYSTIMESTAMP"
  echo "LOGTIME=ALL"
  if [ "$MODE" = "full" ]; then echo "FULL=YES"; else echo "SCHEMAS=$SCHEMAS"; fi
} > "$PARFILE"

EXPDP_CMD="expdp /@$CONNECT_ALIAS PARFILE=$PARFILE"

# ---- idempotency: dump already present for a local DIRECTORY path? ----
already_done="no"
set +e
DIR_PATH="$(connect_db "$SKILL" "$TASK" \
  "SELECT directory_path FROM all_directories WHERE directory_name=UPPER('$DIRECTORY');" 2>/dev/null \
  | grep -Eo '(/[^[:space:]]+|[A-Za-z]:[\\/][^[:space:]]+)' | head -1)"
set -e
if [ -n "$DIR_PATH" ] && [ "$PARALLEL" -le 1 ] 2>/dev/null; then
  [ -f "$DIR_PATH/$DUMPFILE" ] && already_done="yes"
fi
if [ "$already_done" = "yes" ]; then
  echo "[noop] archive dump already present: $DIR_PATH/$DUMPFILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop dumpfile="$DUMPFILE" dir="$DIRECTORY" -- "archive already exists; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] expdp PARFILE that WOULD be used -----" >&2
  cat "$PARFILE" >&2
  echo "----- [dry-run] command -----" >&2
  echo "$EXPDP_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop mode="$MODE" dir="$DIRECTORY" job="$JOB_NAME" -- "dry-run preview; --execute to run archive export"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
ae_precheck() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE DP_DIR=$DIRECTORY
@$SQL_DIR/datapump_validate_directory.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "directory $DIRECTORY exists" -- ae_precheck; then
  exit "$EX_PRECHECK"
fi

if ! command -v expdp >/dev/null 2>&1; then
  echo "ERROR: expdp not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "expdp binary missing"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" dir="$DIRECTORY" job="$JOB_NAME" parallel="$PARALLEL" -- "starting archival Data Pump export"

set +e
EXP_OUT="$(expdp "/@$CONNECT_ALIAS" "PARFILE=$PARFILE" 2>&1)"
EXP_RC=$?
set -e
printf '%s\n' "$EXP_OUT" | _odb_redact >&2

if [ "$EXP_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$EXP_RC" job="$JOB_NAME" -- "expdp archive failed"
  exit "$EX_GENERAL"
fi

ae_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "VARIABLE dp_job VARCHAR2(128)
EXEC :dp_job := '$JOB_NAME';
@$SQL_DIR/datapump_job_status.sql"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "archive job $JOB_NAME terminal/clean" -- ae_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false archive_export_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok job="$JOB_NAME" dumpfile="$DUMPFILE" -- "archival export completed and verified"
exit "$EX_OK"
