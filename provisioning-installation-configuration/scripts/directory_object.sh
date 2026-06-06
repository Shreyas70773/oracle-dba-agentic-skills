#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Oracle DIRECTORY object management for 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through the SQLcl MCP-saved connection dba_ai_conn (wallet). mechanism: sqlcl-mcp.
#
# Subcommands:
#   list                                       (T1) list directory objects + grants. Read-only.
#   create --name NAME --path OSPATH           (T2) CREATE OR REPLACE DIRECTORY (+ optional grant).
#          [--grantee ROLE_OR_USER] [--grant READ|WRITE|READWRITE]
#   drop   --name NAME                         (T2) DROP DIRECTORY. Idempotent (missing -> no-op).
#
# Idempotent: create no-ops when the directory already points to --path and any
#   requested grant already exists; drop no-ops when the directory is absent.
# Reversible: create's reverse is drop (and vice-versa). Dropping a DIRECTORY only
#   removes the dictionary registration; the OS files are untouched -> low blast radius (T2).
#
# SECURITY: a DIRECTORY exposes an OS path to the DB. Grant the minimum (prefer a
#   role, prefer READ-only). NEVER point a directory at $ORACLE_HOME / audit dest /
#   other sensitive locations. The OS path must already exist and be owned/readable
#   by the Oracle software owner (creating the OS dir is a HOST action, not done here).
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   directory_object.sh list
#   directory_object.sh create --name DATA_PUMP_BACKUP_DIR --path /u01/dpdump --grantee DP_ROLE --grant READWRITE --execute
#   directory_object.sh drop   --name DATA_PUMP_BACKUP_DIR --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|create|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|create|drop)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
DIR_NAME="" ; DIR_PATH="" ; DIR_GRANTEE="" ; DIR_GRANT="READWRITE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)    DIR_NAME="${2:?}"; shift 2 ;;
    --path)    DIR_PATH="${2:?}"; shift 2 ;;
    --grantee) DIR_GRANTEE="${2:?}"; shift 2 ;;
    --grant)   DIR_GRANT="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "list directory objects (read-only)"
  if ! connect_db "$SKILL" "dir-list" \
    "COLUMN directory_name FORMAT A30
COLUMN directory_path FORMAT A60
SELECT directory_name, directory_path FROM dba_directories ORDER BY directory_name;
COLUMN grantee FORMAT A24
COLUMN table_name FORMAT A30
COLUMN privilege FORMAT A10
SELECT grantee, table_name, privilege FROM dba_tab_privs
 WHERE privilege IN ('READ','WRITE') AND table_name IN (SELECT directory_name FROM dba_directories)
 ORDER BY table_name, grantee, privilege;"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "dir-list" "$TIER" false ok -- "directory objects listed"
  exit "$EX_OK"
fi

# ============================ CREATE / DROP (T2) ===========================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$DIR_NAME" ]; then
  echo "ERROR: --name is required." >&2
  log_event "$SKILL" "dir-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --name"
  exit "$EX_USAGE"
fi
if ! valid_ident "$DIR_NAME"; then
  echo "ERROR: --name '$DIR_NAME' is not a valid directory object identifier." >&2
  log_event "$SKILL" "dir-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid directory name"
  exit "$EX_USAGE"
fi

if [ "$SUBCMD" = "create" ]; then
  TASK="dir-object-create"
  print_banner "$TIER" "REVERSIBLE" "create directory $DIR_NAME ; --dry-run default ; --execute to act"
  if [ -z "$DIR_PATH" ]; then
    echo "ERROR: --path is required for create." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --path"
    exit "$EX_USAGE"
  fi
  case "$DIR_PATH" in *\'*) echo "ERROR: --path must not contain single quotes." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "quote in path"; exit "$EX_USAGE" ;; esac
  case "$DIR_GRANT" in READ|WRITE|READWRITE) : ;; *) echo "ERROR: --grant must be READ|WRITE|READWRITE." >&2; exit "$EX_USAGE" ;; esac
  if [ -n "$DIR_GRANTEE" ] && ! valid_ident "$DIR_GRANTEE"; then
    echo "ERROR: --grantee '$DIR_GRANTEE' is not a valid identifier." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid grantee"; exit "$EX_USAGE"
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: CREATE OR REPLACE DIRECTORY $DIR_NAME AS '$DIR_PATH' -----" >&2
    [ -n "$DIR_GRANTEE" ] && echo "----- [dry-run] then: GRANT $DIR_GRANT ON DIRECTORY $DIR_NAME TO $DIR_GRANTEE -----" >&2
    echo "(idempotent: no-op if directory already points there and grant already held)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$DIR_NAME" grantee="${DIR_GRANTEE:-none}" -- "dry-run preview; --execute to create directory"
    exit "$EX_OK"
  fi

  if ! connect_db "$SKILL" "$TASK" "DEFINE DIR_NAME=$DIR_NAME
DEFINE DIR_PATH=$DIR_PATH
DEFINE DIR_GRANTEE=$DIR_GRANTEE
DEFINE DIR_GRANT=$DIR_GRANT
@$SQL_DIR/directory_object_create.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$DIR_NAME" -- "create directory failed"
    exit "$EX_GENERAL"
  fi
  dir_postcheck() {
    connect_db "$SKILL" "$TASK" "SELECT directory_name FROM dba_directories WHERE directory_name=UPPER('$DIR_NAME');" \
      | grep -qi "$DIR_NAME"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "directory $DIR_NAME exists" -- dir_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok name="$DIR_NAME" grantee="${DIR_GRANTEE:-none}" -- "directory object ensured"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "drop" ]; then
  TASK="dir-object-drop"
  print_banner "$TIER" "REVERSIBLE" "drop directory $DIR_NAME ; --dry-run default ; --execute to act"
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: DROP DIRECTORY $DIR_NAME -----" >&2
    echo "(idempotent: if it does not exist, the action is a no-op; OS files untouched)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$DIR_NAME" -- "dry-run preview; --execute to drop directory"
    exit "$EX_OK"
  fi
  # Idempotent drop: only issue DROP if present.
  if ! connect_db "$SKILL" "$TASK" \
    "DECLARE v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_directories WHERE directory_name = UPPER('$DIR_NAME');
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: directory $DIR_NAME does not exist.');
  ELSE
    EXECUTE IMMEDIATE 'DROP DIRECTORY \"'||UPPER('$DIR_NAME')||'\"';
    DBMS_OUTPUT.PUT_LINE('OK: dropped directory $DIR_NAME.');
  END IF;
END;
/"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$DIR_NAME" -- "drop directory failed"
    exit "$EX_GENERAL"
  fi
  dir_drop_postcheck() {
    connect_db "$SKILL" "$TASK" "SELECT COUNT(*) c FROM dba_directories WHERE directory_name=UPPER('$DIR_NAME');" \
      | grep -Eq '(^| )0( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "directory $DIR_NAME removed" -- dir_drop_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok name="$DIR_NAME" -- "directory object dropped"
  exit "$EX_OK"
fi
