#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Role creation & assignment for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Creates the role if missing, loads it with the requested (low-risk) system privileges
# and nested roles, then assigns it to the requested users/roles. In-DB work runs
# through SQLcl saved connection dba_ai_conn (wallet); never SYS/SYSTEM; no plaintext.
#
# The SQL blocks DBA-class content from being packaged into a "standard" role (DBA,
# ALL PRIVILEGES, GRANT ANY *, SYSDBA/..., ALTER SYSTEM/DATABASE, CREATE/ALTER/DROP USER)
# -> use references/runbooks.md#privileged-grant for those.
#
# Reversibility: DROP ROLE / REVOKE (see SKILL.md rollback note). Idempotent: existing
# role -> creation NOOP; re-granting held privileges/roles is a no-op in Oracle.
#
# Usage:
#   create_role.sh --role APP_READONLY \
#                  [--sys-privs 'CREATE SESSION'] [--role-privs 'OTHER_ROLE'] \
#                  [--assign-to 'APP_RO,APP_SVC'] [--execute]
#
# Options:
#   --role NAME       role to create (required)
#   --sys-privs LIST  comma-list of system privileges to load into the role (optional)
#   --role-privs LIST comma-list of roles to nest into the role (optional)
#   --assign-to LIST  comma-list of users/roles to grant the role to (optional)
#   --execute         actually act (otherwise dry-run preview)
#   --dry-run         force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="role-create"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "role creation & assignment ; --dry-run default ; --execute to act"

usage() { sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

ROLE=""; SYS_PRIVS=""; ROLE_PRIVS=""; ASSIGN_TO=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --role)       ROLE="${2:?}"; shift 2 ;;
    --sys-privs)  SYS_PRIVS="${2:?}"; shift 2 ;;
    --role-privs) ROLE_PRIVS="${2:?}"; shift 2 ;;
    --assign-to)  ASSIGN_TO="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$ROLE" ] || ! printf '%s' "$ROLE" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --role is required and must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --role"
  exit "$EX_USAGE"
fi
# Lists may contain identifiers, commas and spaces only (no DDL injection).
for list in "$SYS_PRIVS" "$ROLE_PRIVS" "$ASSIGN_TO"; do
  if [ -n "$list" ] && ! printf '%s' "$list" | grep -Eq '^[A-Za-z0-9_$#, ]+$'; then
    echo "ERROR: list '$list' contains unexpected characters." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid list argument"
    exit "$EX_USAGE"
  fi
done

DEFINES="ROLE_NAME=$ROLE
DEFINE SYS_PRIVS=$SYS_PRIVS
DEFINE ROLE_PRIVS=$ROLE_PRIVS
DEFINE ASSIGN_TO=$ASSIGN_TO"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would ensure ROLE \"$ROLE\"; sys-privs=[${SYS_PRIVS:-none}] nested-roles=[${ROLE_PRIVS:-none}] assign-to=[${ASSIGN_TO:-none}] -----" >&2
  echo "(high-risk system privileges are refused by the SQL -> references/runbooks.md#privileged-grant)" >&2
  echo "(idempotent: existing role -> creation no-op; re-granting held privileges/roles is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop role="$ROLE" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/create_role.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" role="$ROLE" -- "role create/assign failed (or high-risk refused)"
  exit "$EX_GENERAL"
fi

# Postcheck: the role now exists.
cr_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT role FROM dba_roles WHERE role = UPPER('$ROLE');" \
    | grep -qi "$ROLE"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "role $ROLE exists" -- cr_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok role="$ROLE" -- "role ensured + grants/assignments asserted"
exit "$EX_OK"
