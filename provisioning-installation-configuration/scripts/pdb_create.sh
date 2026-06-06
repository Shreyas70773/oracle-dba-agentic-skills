#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create a Pluggable Database (PDB) from PDB$SEED in a multitenant CDB.
# Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
#
# IN-DB action routed through SQLcl MCP / saved connection dba_ai_conn (wallet).
# Mechanism: sqlcl-mcp. No SYS/SYSTEM, no plaintext credentials. The PDB admin
# password, if any, is resolved from the Oracle Wallet (ODB_PDB_ADMIN_PWD_ALIAS),
# never passed on argv/env in clear; if absent, the PDB admin account is created
# LOCKED with a random throwaway password (see sql/pdb_create.sql).
#
# Idempotent: an existing PDB of the same name -> no-op (still converges OPEN +
# SAVE STATE). Re-runnable.
#
# Usage:
#   pdb_create.sh --name SALESPDB --admin PDBADMIN --file-dest +DATA            # dry-run preview (default)
#   pdb_create.sh --name SALESPDB --admin PDBADMIN --file-dest /u02/oradata --execute
#   pdb_create.sh --status                                                       # T1 read-only PDB report
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#             5 dry-run guard, 7 postcheck).

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

PDB_NAME=""
ADMIN_USER="PDBADMIN"
FILE_DEST=""
STATUS_ONLY="no"
ORIG_ARGS=("$@")

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)      PDB_NAME="${2:?}"; shift 2 ;;
    --admin)     ADMIN_USER="${2:?}"; shift 2 ;;
    --file-dest) FILE_DEST="${2:?}"; shift 2 ;;
    --status)    STATUS_ONLY="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ----------------------- STATUS (T1, read-only) ----------------------------
if [ "$STATUS_ONLY" = "yes" ]; then
  print_banner "T1" "OBSERVE" "list pluggable databases (read-only)"
  if ! connect_db "$SKILL" "pdb-status" "@$SQL_DIR/pdb_status.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "pdb-status" T1 false ok -- "PDB status reported"
  exit "$EX_OK"
fi

# ----------------------- input validation ----------------------------------
# Oracle identifier (PDB / user) — defends against name injection.
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
# File destination: ASM disk group (+NAME) or an absolute path. No metachars.
valid_dest()  { printf '%s' "$1" | grep -Eq '^(\+[A-Za-z][A-Za-z0-9_]*|/[A-Za-z0-9._/-]+|[A-Za-z]:[\\/][A-Za-z0-9._\\/ -]+)$'; }

TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$PDB_NAME" ] || [ -z "$FILE_DEST" ]; then
  echo "ERROR: --name and --file-dest are required (or use --status)." >&2
  log_event "$SKILL" "pdb-create" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_USAGE" -- "missing --name/--file-dest"
  usage; exit "$EX_USAGE"
fi
if ! valid_ident "$PDB_NAME"; then
  echo "ERROR: --name '$PDB_NAME' is not a valid PDB identifier." >&2
  log_event "$SKILL" "pdb-create" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_USAGE" -- "invalid PDB name"
  exit "$EX_USAGE"
fi
if ! valid_ident "$ADMIN_USER"; then
  echo "ERROR: --admin '$ADMIN_USER' is not a valid user identifier." >&2
  log_event "$SKILL" "pdb-create" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_USAGE" -- "invalid admin user"
  exit "$EX_USAGE"
fi
if ! valid_dest "$FILE_DEST"; then
  echo "ERROR: --file-dest '$FILE_DEST' must be an ASM disk group (+NAME) or absolute path." >&2
  log_event "$SKILL" "pdb-create" "$TIER" "${ODB_DRY_RUN}" fail code="$EX_USAGE" -- "invalid file-dest"
  exit "$EX_USAGE"
fi

TASK="pdb-create"
print_banner "$TIER" "REVERSIBLE" "create PDB $PDB_NAME ; --dry-run default ; --execute to act"

# ----------------------- DRY-RUN (default) ---------------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  cat >&2 <<EOF
----- [dry-run] would create pluggable database -----
  PDB name   : $PDB_NAME
  admin user : $ADMIN_USER (LOCKED unless a wallet password alias is configured)
  file dest  : $FILE_DEST
  SQL        : sql/pdb_create.sql via dba_ai_conn (SQLcl MCP)
  DDL        : CREATE PLUGGABLE DATABASE "$PDB_NAME" FROM PDB\$SEED ... ; OPEN RW ; SAVE STATE
(idempotent: if the PDB already exists, the action is a no-op)
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop name="$PDB_NAME" -- "dry-run preview; --execute to create PDB"
  exit "$EX_OK"
fi

# ----------------------- EXECUTE -------------------------------------------
# Precheck: connected to a CDB root (CREATE PLUGGABLE DATABASE only valid there)
# and the target PDB name is not already present in a bad state. We rely on
# pdb_status.sql output and the SQL script's own CDB$ROOT guard.
cdb_root_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT cdb FROM v\$database; SELECT SYS_CONTEXT('USERENV','CON_NAME') con FROM dual;" \
    | grep -q 'YES'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "connected to a multitenant CDB" -- cdb_root_precheck; then
  exit "$EX_PRECHECK"
fi

# Optional wallet-resolved PDB admin password. ADMIN_PWD is ALWAYS defined for the SQL
# (the SQL never redefines it): the wallet marker when an alias is configured, otherwise
# the '__LOCK__' sentinel so the SQL creates the admin account LOCKED with a random
# throwaway (no default/blank credential ever exists). The actual secret is fetched by
# SQLcl from its secure store using the alias name only — never on argv or in this script.
if [ -n "${ODB_PDB_ADMIN_PWD_ALIAS:-}" ]; then
  ADMIN_PWD_DEFINE="DEFINE ADMIN_PWD=__FROM_WALLET__"
  echo "[info] PDB admin password will resolve from wallet alias '$ODB_PDB_ADMIN_PWD_ALIAS'." >&2
else
  ADMIN_PWD_DEFINE="DEFINE ADMIN_PWD=__LOCK__"
fi

if ! connect_db "$SKILL" "$TASK" \
  "DEFINE PDB_NAME=$PDB_NAME
DEFINE ADMIN_USER=$ADMIN_USER
DEFINE FILE_DEST=$FILE_DEST
$ADMIN_PWD_DEFINE
@$SQL_DIR/pdb_create.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$PDB_NAME" -- "PDB create failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the PDB exists and is OPEN READ WRITE.
pdb_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT open_mode FROM v\$pdbs WHERE UPPER(name)=UPPER('$PDB_NAME');" \
    | grep -q 'READ WRITE'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "PDB $PDB_NAME OPEN READ WRITE" -- pdb_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok name="$PDB_NAME" -- "pluggable database ensured OPEN READ WRITE + SAVE STATE"
exit "$EX_OK"
