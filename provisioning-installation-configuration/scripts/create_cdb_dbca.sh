#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Multitenant CDB creation via DBCA (silent / template) for Oracle 19c & 23ai, EE.
# Covers the task-map items "Database creation via DBCA (silent/template)" and
# "Multitenant CDB creation". HOST/OS operation: dbca runs against a freshly
# provisioned ORACLE_HOME; the database does not exist yet so there is no dba_ai_conn
# to use during creation. mechanism: script. NOT through SQLcl MCP. dbca authenticates
# via the OS (oracle software owner); SYS/SYSTEM passwords are resolved from the Oracle
# Wallet by the wrapper (ODB_SYS_PWD_ALIAS / ODB_SYSTEM_PWD_ALIAS) and passed to dbca
# on STDIN, NEVER on argv/env/files and NEVER logged.
#
# Idempotent: if a database with this --gdbname / SID already exists (oratab / running
#   instance / datafiles) -> no-op (exit 0). Re-runnable.
# Reversible: a DBCA-created database can be removed with `dbca -silent -deleteDatabase`
#   — but deleteDatabase is DESTRUCTIVE (T3) and lives in references/runbooks.md#drop-database.
#
# Post-creation verification uses sql/cdb_verify.sql once dba_ai_conn is reachable.
#
# Usage:
#   create_cdb_dbca.sh --gdbname ORCL --sid ORCL --datafile-dest /u02/oradata \
#       [--template General_Purpose.dbc] [--charset AL32UTF8] [--pdb PDB1] \
#       [--memory-mb 4096] [--storage FS|ASM] [--recovery-dest /u03/fra]   # dry-run (default)
#   create_cdb_dbca.sh ... --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
GDBNAME="" ; SIDNAME="" ; DATA_DEST="" ; TEMPLATE="General_Purpose.dbc" ; CHARSET="AL32UTF8"
PDB_NAME="" ; MEMORY_MB="" ; STORAGE="FS" ; RECOVERY_DEST=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --gdbname)        GDBNAME="${2:?}"; shift 2 ;;
    --sid)            SIDNAME="${2:?}"; shift 2 ;;
    --datafile-dest)  DATA_DEST="${2:?}"; shift 2 ;;
    --template)       TEMPLATE="${2:?}"; shift 2 ;;
    --charset)        CHARSET="${2:?}"; shift 2 ;;
    --pdb)            PDB_NAME="${2:?}"; shift 2 ;;
    --memory-mb)      MEMORY_MB="${2:?}"; shift 2 ;;
    --storage)        STORAGE="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --recovery-dest)  RECOVERY_DEST="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="create-cdb-dbca"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,29}$'; }
valid_dest()  { printf '%s' "$1" | grep -Eq '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$'; }

[ -z "$SIDNAME" ] && SIDNAME="$GDBNAME"
if [ -z "$GDBNAME" ] || ! valid_ident "$GDBNAME"; then
  echo "ERROR: --gdbname is required and must be a valid DB name." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --gdbname"; exit "$EX_USAGE"
fi
if ! valid_ident "$SIDNAME"; then
  echo "ERROR: --sid '$SIDNAME' is not a valid SID." >&2; exit "$EX_USAGE"
fi
if [ -z "$DATA_DEST" ] || ! valid_dest "$DATA_DEST"; then
  echo "ERROR: --datafile-dest is required (absolute path or +ASM disk group)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid/missing --datafile-dest"; exit "$EX_USAGE"
fi
case "$STORAGE" in FS|ASM) : ;; *) echo "ERROR: --storage must be FS or ASM." >&2; exit "$EX_USAGE" ;; esac
[ -n "$PDB_NAME" ] && { valid_ident "$PDB_NAME" || { echo "ERROR: --pdb '$PDB_NAME' invalid." >&2; exit "$EX_USAGE"; }; }
[ -n "$MEMORY_MB" ] && { printf '%s' "$MEMORY_MB" | grep -Eq '^[0-9]{3,7}$' || { echo "ERROR: --memory-mb must be numeric MB." >&2; exit "$EX_USAGE"; }; }

print_banner "$TIER" "REVERSIBLE" "DBCA create CDB $GDBNAME ; --dry-run default ; --execute to act"

# Build the dbca silent command (CDB with one PDB, multitenant — 23ai is CDB-only,
# 19c is CDB-by-default). Passwords are NOT placed here; dbca reads them from STDIN.
DBCA_ARGS=( -silent -createDatabase
  -templateName "$TEMPLATE"
  -gdbName "$GDBNAME"
  -sid "$SIDNAME"
  -createAsContainerDatabase true
  -characterSet "$CHARSET"
  -emConfiguration NONE
  -redoLogFileSize 512 )
if [ -n "$PDB_NAME" ]; then
  DBCA_ARGS+=( -numberOfPDBs 1 -pdbName "$PDB_NAME" )
else
  DBCA_ARGS+=( -numberOfPDBs 0 )
fi
DBCA_ARGS+=( -storageType "$STORAGE" -datafileDestination "$DATA_DEST" )
[ -n "$RECOVERY_DEST" ] && DBCA_ARGS+=( -recoveryAreaDestination "$RECOVERY_DEST" )
[ -n "$MEMORY_MB" ]     && DBCA_ARGS+=( -totalMemory "$MEMORY_MB" )
# Passwords supplied interactively on STDIN (never argv): -sysPassword / -systemPassword
DBCA_ARGS+=( -sysPassword "__STDIN__" -systemPassword "__STDIN__" )

# Idempotency: does a DB / instance / oratab entry already exist for this SID?
db_exists() {
  if [ -r /etc/oratab ] && grep -Eq "^$SIDNAME:" /etc/oratab; then return 0; fi
  if pgrep -f "ora_pmon_$SIDNAME$" >/dev/null 2>&1; then return 0; fi
  if [ -d "$DATA_DEST/$GDBNAME" ] || [ -d "$DATA_DEST/$(printf '%s' "$GDBNAME" | tr 'A-Z' 'a-z')" ]; then return 0; fi
  return 1
}

if db_exists; then
  echo "[noop] a database/instance/oratab entry for SID '$SIDNAME' already exists -> no-op." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop sid="$SIDNAME" gdbname="$GDBNAME" -- "database already exists; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN (default) ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run dbca (passwords on STDIN, never argv) -----" >&2
  printf 'dbca' >&2
  for a in "${DBCA_ARGS[@]}"; do
    [ "$a" = "__STDIN__" ] && a="<from-wallet-on-stdin>"
    printf ' %q' "$a" >&2
  done
  printf '\n' >&2
  echo "(idempotent: if SID '$SIDNAME' already exists, the action is a no-op)" >&2
  echo "(reversible: delete with dbca -silent -deleteDatabase -> references/runbooks.md#drop-database, T3)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop sid="$SIDNAME" gdbname="$GDBNAME" template="$TEMPLATE" -- "dry-run preview; --execute to create CDB via DBCA"
  exit "$EX_OK"
fi

# ---- EXECUTE ----
if ! command -v dbca >/dev/null 2>&1; then
  echo "ERROR: dbca not found on PATH (ORACLE_HOME/bin not in PATH?)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "dbca not found"; exit "$EX_CONNECT"
fi

# Resolve SYS/SYSTEM passwords from the wallet (alias names only; values never logged).
if [ -z "${ODB_SYS_PWD_ALIAS:-}" ] || [ -z "${ODB_SYSTEM_PWD_ALIAS:-}" ]; then
  echo "ERROR: set ODB_SYS_PWD_ALIAS and ODB_SYSTEM_PWD_ALIAS (wallet aliases) before --execute." >&2
  echo "       SYS/SYSTEM passwords must come from the Oracle Wallet, never plaintext." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "missing wallet password aliases"; exit "$EX_SECRET"
fi
# The site wallet-read hook prints the secret to stdout for the alias (mkstore/CMU/etc).
# We capture into a fd, feed dbca STDIN, and never echo/log the value.
if [ -z "${ODB_WALLET_READ_CMD:-}" ]; then
  echo "ERROR: ODB_WALLET_READ_CMD is not set; cannot resolve wallet secrets for dbca STDIN." >&2
  echo "       Define a read-only command that prints the secret for a given alias, e.g.:" >&2
  echo "         export ODB_WALLET_READ_CMD='mkstore -wrl \$WALLET -viewEntry'   # site-specific" >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "no wallet read command configured"; exit "$EX_SECRET"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok sid="$SIDNAME" gdbname="$GDBNAME" -- "starting DBCA CDB creation"

set +e
# Feed both passwords on STDIN in dbca's prompt order (sys, then system). The values
# are produced by the site wallet read command and never appear on argv or in logs.
{
  "$ODB_WALLET_READ_CMD" "$ODB_SYS_PWD_ALIAS"
  "$ODB_WALLET_READ_CMD" "$ODB_SYSTEM_PWD_ALIAS"
} | dbca "${DBCA_ARGS[@]}" >/tmp/dbca_$$.out 2>&1
DBCA_RC=$?
set -e
# Redact then surface dbca output.
_odb_redact < /tmp/dbca_$$.out >&2 || true
rm -f /tmp/dbca_$$.out

if [ "$DBCA_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$DBCA_RC" -- "dbca failed"
  exit "$EX_GENERAL"
fi

# Postcheck: dba_ai_conn now reachable and reports a healthy CDB.
cdb_postcheck() { connect_db "$SKILL" "$TASK" "@$SQL_DIR/cdb_verify.sql" | grep -qi 'YES'; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "CDB $GDBNAME healthy (CDB=YES, OPEN)" -- cdb_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok sid="$SIDNAME" gdbname="$GDBNAME" -- "CDB created via DBCA and verified"
exit "$EX_OK"
