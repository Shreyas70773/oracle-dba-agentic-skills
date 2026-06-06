#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# PDB clone / refresh for Oracle 19c & 23ai, EE, single_instance / Data Guard.
#
# What it does:
#   * create  : create a (hot) clone PDB from a source PDB — local or over a DB link;
#               optionally as a REFRESHABLE clone (MANUAL/EVERY) for repeatable refresh.
#   * refresh : pull the latest source redo into an existing refreshable clone PDB.
#   All in-DB work is routed through SQLcl on the saved wallet connection dba_ai_conn
#   (mechanism sqlcl-mcp): sql/pdb_clone.sql / sql/pdb_refresh.sql.
#
#   Idempotent:
#     - create  : if the target PDB already exists -> no-op (exit 0).
#     - refresh : if the PDB is not refreshable -> no-op ; refreshing a current clone
#                 applies zero redo.
#   Dry-run is DEFAULT: prints the SQL that WOULD run; changes nothing.
#
# Reversibility: a clone PDB is removed with sql/pdb_drop.sql (TIER-3, human-gated)
#   — that is the rollback. See references/runbooks.md#pdb-clone.
#
# Credentials: in-DB actions use the wallet-backed saved connection dba_ai_conn via
#   connect_db. No SYS/SYSTEM, no plaintext anywhere.
#
# Usage:
#   pdb_clone_refresh.sh --op create  --source SALES_PROD --target SALES_TEST [options]
#   pdb_clone_refresh.sh --op refresh --target SALES_TEST [--execute]
#
# Options:
#   --op create|refresh        operation (required)
#   --source NAME              source PDB (required for create)
#   --target NAME              target/clone PDB (required)
#   --db-link NAME             remote source DB link (create only; default local)
#   --refresh-mode none|manual|every   refreshable-clone mode (create; default none)
#   --refresh-mins N           interval minutes when --refresh-mode every (default 60)
#   --file-convert "'a','b'"   PDB_FILE_NAME_CONVERT pairs (non-OMF; default none)
#   --execute                  actually act (otherwise dry-run preview only)
#   --dry-run                  force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="cloning"
TASK="pdb-clone-refresh"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "PDB clone/refresh ; --dry-run default ; --execute to act"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

# ---- defaults ----
OP=""
SOURCE_PDB=""
TARGET_PDB=""
DB_LINK="NONE"
REFRESH_MODE="none"
REFRESH_MINS="60"
FILE_CONVERT="NONE"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --op)            OP="${2:?}"; shift 2 ;;
    --source)        SOURCE_PDB="${2:?}"; shift 2 ;;
    --target)        TARGET_PDB="${2:?}"; shift 2 ;;
    --db-link)       DB_LINK="${2:?}"; shift 2 ;;
    --refresh-mode)  REFRESH_MODE="${2:?}"; shift 2 ;;
    --refresh-mins)  REFRESH_MINS="${2:?}"; shift 2 ;;
    --file-convert)  FILE_CONVERT="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
case "$OP" in
  create|refresh) : ;;
  *) echo "ERROR: --op must be create|refresh." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad/missing --op"
     exit "$EX_USAGE" ;;
esac
if [ -z "$TARGET_PDB" ]; then
  echo "ERROR: --target is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --target"
  exit "$EX_USAGE"
fi
if [ "$OP" = "create" ] && [ -z "$SOURCE_PDB" ]; then
  echo "ERROR: --op create requires --source." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --source"
  exit "$EX_USAGE"
fi

# Map refresh mode to SQL token.
case "$REFRESH_MODE" in
  none)   REFRESH_TOK="NONE" ;;
  manual) REFRESH_TOK="MANUAL" ;;
  every)  REFRESH_TOK="EVERY" ;;
  *) echo "ERROR: --refresh-mode must be none|manual|every." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad refresh-mode"
     exit "$EX_USAGE" ;;
esac

# ---- build the SQLcl preamble + @script ----
if [ "$OP" = "create" ]; then
  SQL_PREAMBLE="DEFINE SRC_PDB=$SOURCE_PDB
DEFINE TGT_PDB=$TARGET_PDB
DEFINE DB_LINK=$DB_LINK
DEFINE REFRESH=$REFRESH_TOK
DEFINE REFRESH_MINS=$REFRESH_MINS
DEFINE FILE_CONVERT=$FILE_CONVERT"
  SQL_SCRIPT="$SQL_DIR/pdb_clone.sql"
  if [ "$REFRESH_TOK" = "NONE" ]; then EXPECT="OPEN"; else EXPECT="MOUNTED"; fi
else
  SQL_PREAMBLE="DEFINE TGT_PDB=$TARGET_PDB"
  SQL_SCRIPT="$SQL_DIR/pdb_refresh.sql"
  EXPECT="REFRESHABLE"
fi

# ---- idempotency / state probe (read-only) ----
TARGET_STATE="$(connect_db "$SKILL" "$TASK" \
  "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT NVL(MAX(open_mode),'ABSENT') FROM v\$pdbs WHERE UPPER(name)=UPPER('$TARGET_PDB');" \
  2>/dev/null | grep -Eo 'READ WRITE|READ ONLY|MOUNTED|MIGRATE|ABSENT' | head -n1 || true)"
[ -z "$TARGET_STATE" ] && TARGET_STATE="UNKNOWN"

if [ "$OP" = "create" ] && [ "$TARGET_STATE" != "ABSENT" ] && [ "$TARGET_STATE" != "UNKNOWN" ]; then
  echo "[noop] PDB $TARGET_PDB already exists (state=$TARGET_STATE); nothing to create." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop pdb="$TARGET_PDB" state="$TARGET_STATE" -- "clone already exists; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] in-DB action that WOULD run via dba_ai_conn -----" >&2
  echo "op=$OP target=$TARGET_PDB source=${SOURCE_PDB:-n/a} db_link=$DB_LINK refresh_mode=$REFRESH_MODE" >&2
  printf '%s\n@%s\n' "$SQL_PREAMBLE" "$SQL_SCRIPT" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop op="$OP" pdb="$TARGET_PDB" refresh="$REFRESH_MODE" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck: for create, the target must be ABSENT; for refresh it must be REFRESHABLE.
if [ "$OP" = "create" ]; then
  pdb_precheck() { connect_db "$SKILL" "$TASK" \
    "DEFINE TGT_PDB=$TARGET_PDB
DEFINE EXPECT=ABSENT
@$SQL_DIR/pdb_clone_status.sql"; }
else
  pdb_precheck() { connect_db "$SKILL" "$TASK" \
    "DEFINE TGT_PDB=$TARGET_PDB
DEFINE EXPECT=REFRESHABLE
@$SQL_DIR/pdb_clone_status.sql"; }
fi
if ! precheck "$SKILL" "$TASK" "$TIER" "target $TARGET_PDB in expected pre-state" -- pdb_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok op="$OP" pdb="$TARGET_PDB" -- "starting PDB $OP"

if ! connect_db "$SKILL" "$TASK" "$SQL_PREAMBLE
@$SQL_SCRIPT"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" op="$OP" pdb="$TARGET_PDB" -- "PDB $OP failed"
  exit "$EX_GENERAL"
fi

# Postcheck: verify resulting state.
pdb_postcheck() { connect_db "$SKILL" "$TASK" \
  "DEFINE TGT_PDB=$TARGET_PDB
DEFINE EXPECT=$EXPECT
@$SQL_DIR/pdb_clone_status.sql"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "target $TARGET_PDB reached $EXPECT" -- pdb_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false pdb_op_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok op="$OP" pdb="$TARGET_PDB" expect="$EXPECT" -- "PDB $OP completed"
exit "$EX_OK"
