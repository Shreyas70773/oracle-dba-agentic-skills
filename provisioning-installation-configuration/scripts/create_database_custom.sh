#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute renders the runbook-gated plan
#
# Database creation via CUSTOM scripts (manual CREATE DATABASE) for Oracle 19c & 23ai,
# EE. Covers the task-map item "Database creation via custom scripts". HOST/OS
# operation: a from-scratch CREATE DATABASE needs the instance started NOMOUNT from a
# pfile and a SYSDBA ("/ as sysdba") connection, then the catalog/catproc scripts —
# the DB does not exist yet so there is NO dba_ai_conn during the build. mechanism: script.
#
# DELIBERATE SCOPE: this wrapper VALIDATES inputs, renders the exact CREATE DATABASE
# statement (sql/create_database_custom.sql) and the ordered post-create catalog steps,
# and emits the runbook plan. The actual NOMOUNT start + SYSDBA CREATE DATABASE +
# catalog build is a SYSDBA, multi-step, host-level procedure that this skill runs
# RUNBOOK-DRIVEN (references/runbooks.md#custom-create), per "when in doubt, runbook".
# DBCA (create_cdb_dbca.sh) is the automated path; use custom scripts only when a
# template will not do. Default behaviour is preview; --execute prints the gated plan.
#
# Reversible: a newly-created DB can be removed (shutdown abort + remove files) — that
# is DROP DATABASE, DESTRUCTIVE (T3) -> references/runbooks.md#drop-database.
#
# Secrets: SYS/SYSTEM passwords resolve from the Oracle Wallet at runbook runtime
# (ODB_SYS_PWD_ALIAS / ODB_SYSTEM_PWD_ALIAS); never plaintext, never logged.
#
# Usage:
#   create_database_custom.sh --db-name ORCL --data-dest /u02/oradata --redo-dest /u03/oradata \
#       [--charset AL32UTF8] [--ncharset AL16UTF16]        # dry-run preview (default)
#   create_database_custom.sh ... --execute                # render the runbook-gated plan
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#custom-create"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
DB_NAME="" ; DATA_DEST="" ; REDO_DEST="" ; CHARSET="AL32UTF8" ; NCHARSET="AL16UTF16"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --db-name)   DB_NAME="${2:?}"; shift 2 ;;
    --data-dest) DATA_DEST="${2:?}"; shift 2 ;;
    --redo-dest) REDO_DEST="${2:?}"; shift 2 ;;
    --charset)   CHARSET="${2:?}"; shift 2 ;;
    --ncharset)  NCHARSET="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="create-database-custom"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,29}$'; }
valid_dest()  { printf '%s' "$1" | grep -Eq '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$'; }

if [ -z "$DB_NAME" ] || ! valid_ident "$DB_NAME"; then
  echo "ERROR: --db-name is required and must be a valid DB name." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --db-name"; exit "$EX_USAGE"
fi
[ -z "$REDO_DEST" ] && REDO_DEST="$DATA_DEST"
if [ -z "$DATA_DEST" ] || ! valid_dest "$DATA_DEST" || ! valid_dest "$REDO_DEST"; then
  echo "ERROR: --data-dest (and optional --redo-dest) must be absolute paths or +ASM disk groups." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing dest"; exit "$EX_USAGE"
fi

print_banner "$TIER" "REVERSIBLE" "custom CREATE DATABASE plan for $DB_NAME ; --dry-run default ; --execute prints runbook plan"

render_plan() {
  cat >&2 <<EOF
================================================================================
  CUSTOM CREATE DATABASE plan for "$DB_NAME"  (multitenant CDB; 19c & 23ai)
  This is a SYSDBA, host-level, multi-step build. Follow the runbook:
      $RUNBOOK
--------------------------------------------------------------------------------
  Resolved inputs (validated):
    DB_NAME   : $DB_NAME
    DATA_DEST : $DATA_DEST
    REDO_DEST : $REDO_DEST
    CHARSET   : $CHARSET     NCHARSET: $NCHARSET
  Ordered steps (each run by the operator under the change ticket):
    1. Create dirs ($DATA_DEST, $REDO_DEST), pfile (db_name, control_files,
       enable_pluggable_database=TRUE, db_block_size, sga/pga, undo_management=AUTO).
    2. export ORACLE_SID=$DB_NAME ; sqlplus / as sysdba ; STARTUP NOMOUNT PFILE=...
    3. @ $SQL_DIR/create_database_custom.sql
         DEFINEs: DB_NAME / DATA_DEST / REDO_DEST / CHARSET / NCHARSET, and
         SYS_PWD / SYSTEM_PWD resolved from the wallet (ODB_SYS_PWD_ALIAS /
         ODB_SYSTEM_PWD_ALIAS) at runtime — never typed, never logged.
    4. @?/rdbms/admin/catalog.sql ; @?/rdbms/admin/catproc.sql ;
       perl ?/rdbms/admin/catcon.pl ... (multitenant catalog) ;
       @?/sqlplus/admin/pupbld.sql (as SYSTEM).
    5. CREATE SPFILE FROM PFILE ; SHUTDOWN IMMEDIATE ; STARTUP.
    6. Register listener / oratab ; create the SQLcl saved connection dba_ai_conn
       (wallet-backed) for this new DB.
    7. Verify:  connect_db provisioning create-database-custom "@$SQL_DIR/cdb_verify.sql"
  Reversible: remove via DROP DATABASE -> references/runbooks.md#drop-database (T3).
================================================================================
EOF
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] CREATE DATABASE statement that WOULD be issued -----" >&2
  sed -n '35,62p' "$SQL_DIR/create_database_custom.sql" >&2 2>/dev/null || true
  render_plan
  log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB_NAME" -- "dry-run preview; --execute renders the runbook-gated plan"
  exit "$EX_OK"
fi

# --execute: a from-scratch CREATE DATABASE is SYSDBA + host orchestration -> runbook.
# We print the exact plan and STOP (no auto NOMOUNT/CREATE). This is the sanctioned,
# auditable behaviour for this task. DBCA (create_cdb_dbca.sh) is the automated path.
render_plan
echo "[stop] custom from-scratch CREATE DATABASE is runbook-driven (SYSDBA, multi-step)." >&2
echo "       Follow $RUNBOOK with a change ticket. For automated creation use create_cdb_dbca.sh." >&2
log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB_NAME" runbook="$RUNBOOK" -- "custom-create plan rendered; operator follows runbook"
exit "$EX_OK"
