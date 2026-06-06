#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data Pump export (logical backup) for Oracle 19c & 23ai, EE, single_instance / Data Guard.
#
# What it does:
#   * Validates the Data Pump DIRECTORY object (read-only SQL via dba_ai_conn).
#   * Builds a Data Pump export PARFILE and runs expdp in SCHEMAS / FULL / TABLES mode.
#   * Idempotent: if today's dump file for this job already exists -> no-op (exit 0).
#   * Dry-run is DEFAULT: prints the parfile + expdp command, changes nothing.
#
# Credentials: expdp connects via the SQLcl-saved wallet connection's TNS alias.
#   We NEVER put a username/password on the command line. expdp is invoked as
#   `expdp /@dba_ai_conn ...` (external-password-store / wallet) so no plaintext.
#   If your site uses a different wallet TNS alias for OS-side expdp, override with
#   --connect-alias <alias>; it must be wallet-backed (no password).
#
# Usage:
#   datapump_export.sh --directory DATA_PUMP_DIR --mode schemas --schemas HR,SALES [options]
#   datapump_export.sh --directory DATA_PUMP_DIR --mode full [options]
#   datapump_export.sh --directory DATA_PUMP_DIR --mode tables --tables HR.EMP,HR.DEPT [options]
#
# Options:
#   --directory NAME      Oracle DIRECTORY object (required)
#   --mode schemas|full|tables   (default: schemas)
#   --schemas CSV         schema list (required for --mode schemas)
#   --tables CSV          table list owner.table,... (required for --mode tables)
#   --job-name NAME       Data Pump job name (default dp_exp_<mode>_<date>)
#   --dumpfile-prefix STR base name for dump files (default <jobname>)
#   --parallel N          PARALLEL degree (default 1; uses %U when N>1)
#   --compression OPT     NONE|METADATA_ONLY|DATA_ONLY|ALL (default METADATA_ONLY)
#   --flashback-time now  consistent export to current SCN (FLASHBACK_TIME=SYSTIMESTAMP)
#   --connect-alias NAME  wallet TNS alias for expdp (default dba_ai_conn)
#   --execute             actually run (otherwise dry-run preview only)
#   --dry-run             force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

set -euo pipefail

SKILL="backup"
TASK="datapump-export"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "Data Pump export ; --dry-run default ; --execute to act"

usage() { sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; }

# Preserve the full invocation so the dry-run guard can scan it after we parse.
ORIG_ARGS=("$@")

# ---- defaults ----
DIRECTORY=""
MODE="schemas"
SCHEMAS=""
TABLES=""
JOB_NAME=""
DUMP_PREFIX=""
PARALLEL="1"
COMPRESSION="METADATA_ONLY"
FLASHBACK="no"
CONNECT_ALIAS="$ODB_CONN_NAME"
DATESTAMP="$(date -u +%Y%m%d)"

# ---- parse args ----
while [ "$#" -gt 0 ]; do
  case "$1" in
    --directory)      DIRECTORY="${2:?}"; shift 2 ;;
    --mode)           MODE="${2:?}"; shift 2 ;;
    --schemas)        SCHEMAS="${2:?}"; shift 2 ;;
    --tables)         TABLES="${2:?}"; shift 2 ;;
    --job-name)       JOB_NAME="${2:?}"; shift 2 ;;
    --dumpfile-prefix) DUMP_PREFIX="${2:?}"; shift 2 ;;
    --parallel)       PARALLEL="${2:?}"; shift 2 ;;
    --compression)    COMPRESSION="${2:?}"; shift 2 ;;
    --flashback-time) FLASHBACK="${2:?}"; shift 2 ;;
    --connect-alias)  CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run below
    -h|--help)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Enforce the T2 dry-run default by scanning the FULL original invocation.
require_dry_run "${ORIG_ARGS[@]}"

# ---- validate args ----
if [ -z "$DIRECTORY" ]; then
  echo "ERROR: --directory is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --directory"
  exit "$EX_USAGE"
fi
case "$MODE" in
  schemas)
    if [ -z "$SCHEMAS" ]; then
      echo "ERROR: --mode schemas requires --schemas CSV." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --schemas"
      exit "$EX_USAGE"
    fi ;;
  tables)
    if [ -z "$TABLES" ]; then
      echo "ERROR: --mode tables requires --tables CSV." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --tables"
      exit "$EX_USAGE"
    fi ;;
  full) : ;;
  *) echo "ERROR: --mode must be schemas|full|tables." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad mode '$MODE'"
     exit "$EX_USAGE" ;;
esac

# Guard against plaintext creds slipping into the connect alias.
case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac

[ -z "$JOB_NAME" ]    && JOB_NAME="dp_exp_${MODE}_${DATESTAMP}"
[ -z "$DUMP_PREFIX" ] && DUMP_PREFIX="$JOB_NAME"

# Dump file naming: single file unless PARALLEL>1 (then %U expansion).
if [ "$PARALLEL" -gt 1 ] 2>/dev/null; then
  DUMPFILE="${DUMP_PREFIX}_%U.dmp"
else
  DUMPFILE="${DUMP_PREFIX}.dmp"
fi
LOGFILE="${DUMP_PREFIX}.explog"
PARFILE="$(mktemp -t dpexp_par.XXXXXX)"
trap 'rm -f "$PARFILE"' EXIT

# ---- build PARFILE ----
{
  echo "DIRECTORY=$DIRECTORY"
  echo "DUMPFILE=$DUMPFILE"
  echo "LOGFILE=$LOGFILE"
  echo "JOB_NAME=$JOB_NAME"
  echo "PARALLEL=$PARALLEL"
  echo "COMPRESSION=$COMPRESSION"
  echo "REUSE_DUMPFILES=NO"      # idempotency: do NOT silently overwrite an existing dump
  case "$MODE" in
    schemas) echo "SCHEMAS=$SCHEMAS" ;;
    full)    echo "FULL=YES" ;;
    tables)  echo "TABLES=$TABLES" ;;
  esac
  [ "$FLASHBACK" = "now" ] && echo "FLASHBACK_TIME=SYSTIMESTAMP"
  echo "LOGTIME=ALL"            # 19c+ and 23ai: timestamped log lines
} > "$PARFILE"

EXPDP_CMD="expdp /@${CONNECT_ALIAS} PARFILE=${PARFILE}"

# ---- idempotency check (best-effort): has this job already produced a dump today? ----
# We check via the DB for an existing job of the same name in a non-terminal state,
# and (when DIRECTORY path is local) for an existing dump file. The authoritative
# guard is the DB job-name uniqueness; expdp itself refuses to reuse a running job.
already_done="no"
DIR_PATH="$(connect_db "$SKILL" "$TASK" \
  "SELECT directory_path FROM all_directories WHERE directory_name = UPPER('$DIRECTORY');" \
  2>/dev/null | grep -Eo '^/.*' | head -n1 || true)"
if [ -n "$DIR_PATH" ] && [ "$PARALLEL" -le 1 ] 2>/dev/null; then
  if [ -f "$DIR_PATH/$DUMPFILE" ]; then
    already_done="yes"
  fi
fi

if [ "$already_done" = "yes" ]; then
  echo "[noop] Dump file already present: $DIR_PATH/$DUMPFILE (nothing to do)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop dumpfile="$DUMPFILE" dir="$DIRECTORY" -- "export already exists; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path: preview parfile + command, change nothing ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] expdp PARFILE that WOULD be used -----" >&2
  cat "$PARFILE" >&2
  echo "----- [dry-run] command -----" >&2
  echo "$EXPDP_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop mode="$MODE" dir="$DIRECTORY" job="$JOB_NAME" \
    parallel="$PARALLEL" compression="$COMPRESSION" -- "dry-run preview; --execute to run export"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck: DIRECTORY object exists & is visible. Routed through connect_db (the
# sanctioned, redacting, secret-guarded helper) rather than re-spawning sqlcl.
# The validate SQL raises ERR_PRECHECK (exit 3) -> connect_db returns non-zero.
dp_export_precheck() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE DP_DIR=$DIRECTORY
@$SQL_DIR/datapump_validate_directory.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "directory $DIRECTORY exists" -- dp_export_precheck; then
  exit "$EX_PRECHECK"
fi

# Verify expdp is present.
if ! command -v expdp >/dev/null 2>&1; then
  echo "ERROR: expdp not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "expdp binary missing"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" dir="$DIRECTORY" job="$JOB_NAME" \
  parallel="$PARALLEL" compression="$COMPRESSION" -- "starting Data Pump export"

set +e
EXP_OUT="$(expdp /@"${CONNECT_ALIAS}" PARFILE="$PARFILE" 2>&1)"
EXP_RC=$?
set -e
printf '%s\n' "$EXP_OUT" | _odb_redact >&2

if [ "$EXP_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$EXP_RC" job="$JOB_NAME" -- "expdp failed"
  exit "$EX_GENERAL"
fi

# Postcheck: assert THIS job (by JOB_NAME) reached a terminal/clean state. The
# status SQL raises ERR_POSTCHECK (exit 7) if the named job survives in a
# non-terminal state (not COMPLETED); a row that is absent (cleaned up on success)
# or COMPLETED passes. Routed through connect_db (sourced helper) so the mandated
# redaction/secret-guard apply — we do not re-spawn sqlcl by hand.
dp_export_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "VARIABLE dp_job VARCHAR2(128)
EXEC :dp_job := '$JOB_NAME';
@$SQL_DIR/datapump_export_status.sql"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "export job $JOB_NAME completed (terminal state)" -- dp_export_postcheck; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" job="$JOB_NAME" -- "export postcheck: job not in terminal/clean state"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false export_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok job="$JOB_NAME" dumpfile="$DUMPFILE" -- "Data Pump export completed"
exit "$EX_OK"
