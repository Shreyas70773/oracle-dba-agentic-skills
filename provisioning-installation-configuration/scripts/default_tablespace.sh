#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set=T2 (--dry-run default ; --execute to act)
#
# Database DEFAULT (permanent) + DEFAULT TEMPORARY tablespace configuration.
# Oracle 19c & 23ai, EE, single_instance / Data Guard. In-DB via SQLcl MCP-saved
# connection dba_ai_conn (wallet). mechanism: sqlcl-mcp.
#
# Subcommands:
#   show                                       (T1) print current DB defaults. Read-only.
#   set [--perm TBS] [--temp TEMP_TBS]         (T2) ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE.
#
# Idempotent: each scope no-ops when the default already equals the target. The SQL
#   verifies the target exists and is the correct type (PERMANENT / TEMPORARY) first.
# Reversible: the CURRENT defaults are printed as your rollback values; re-run 'set'
#   with the old name to revert. Changing the default does NOT move existing data and
#   only affects newly-created users without an explicit clause -> low blast radius (T2).
#   In multitenant this sets the default for the CONTAINER dba_ai_conn points at.
#
# Secrets: wallet only via dba_ai_conn. No SYSDBA, no plaintext.
#
# Usage:
#   default_tablespace.sh show
#   default_tablespace.sh set --perm USERS --temp TEMP --execute
#   default_tablespace.sh set --temp TEMP --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  show|set) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected show|set)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
DEF_PERM="" ; DEF_TEMP=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --perm)  DEF_PERM="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --temp)  DEF_TEMP="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ SHOW (T1) ====================================
if [ "$SUBCMD" = "show" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "show database default tablespaces (read-only)"
  if ! connect_db "$SKILL" "default-ts-show" \
    "COLUMN property_name FORMAT A35
COLUMN property_value FORMAT A35
SELECT property_name, property_value FROM database_properties
 WHERE property_name IN ('DEFAULT_PERMANENT_TABLESPACE','DEFAULT_TEMP_TABLESPACE') ORDER BY property_name;"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "default-ts-show" "$TIER" false ok -- "default tablespaces shown"
  exit "$EX_OK"
fi

# ============================ SET (T2) =====================================
TIER="T2"
TASK="default-ts-set"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$DEF_PERM" ] && [ -z "$DEF_TEMP" ]; then
  echo "ERROR: supply at least one of --perm / --temp for 'set'." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "no --perm/--temp"
  exit "$EX_USAGE"
fi
if [ -n "$DEF_PERM" ] && ! valid_ident "$DEF_PERM"; then
  echo "ERROR: --perm '$DEF_PERM' is not a valid tablespace identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid perm tablespace"; exit "$EX_USAGE"
fi
if [ -n "$DEF_TEMP" ] && ! valid_ident "$DEF_TEMP"; then
  echo "ERROR: --temp '$DEF_TEMP' is not a valid tablespace identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid temp tablespace"; exit "$EX_USAGE"
fi

print_banner "$TIER" "REVERSIBLE" "set DB default tablespaces ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  [ -n "$DEF_PERM" ] && echo "----- [dry-run] would run: ALTER DATABASE DEFAULT TABLESPACE $DEF_PERM -----" >&2
  [ -n "$DEF_TEMP" ] && echo "----- [dry-run] would run: ALTER DATABASE DEFAULT TEMPORARY TABLESPACE $DEF_TEMP -----" >&2
  echo "(current defaults are printed as rollback values when run with --execute)" >&2
  echo "(idempotent: a scope already at the target is a no-op; target must exist + match type)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop perm="${DEF_PERM:-none}" temp="${DEF_TEMP:-none}" -- "dry-run preview; --execute to set defaults"
  exit "$EX_OK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE DEF_PERM=$DEF_PERM
DEFINE DEF_TEMP=$DEF_TEMP
@$SQL_DIR/default_tablespace_set.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "set default tablespaces failed"
  exit "$EX_GENERAL"
fi

# Postcheck: requested scope(s) now reflected in database_properties.
default_ts_postcheck() {
  local ok=0
  if [ -n "$DEF_PERM" ]; then
    connect_db "$SKILL" "$TASK" "SELECT property_value FROM database_properties WHERE property_name='DEFAULT_PERMANENT_TABLESPACE';" \
      | grep -qi "$DEF_PERM" || ok=1
  fi
  if [ -n "$DEF_TEMP" ]; then
    connect_db "$SKILL" "$TASK" "SELECT property_value FROM database_properties WHERE property_name='DEFAULT_TEMP_TABLESPACE';" \
      | grep -qi "$DEF_TEMP" || ok=1
  fi
  return "$ok"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "default tablespaces persisted" -- default_ts_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok perm="${DEF_PERM:-none}" temp="${DEF_TEMP:-none}" -- "default tablespaces set"
exit "$EX_OK"
