#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Standard access-request fulfillment for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. Grants (or REVOKEs) a PRE-APPROVED catalogued role or a low-risk system
# privilege to a user/role. In-DB work runs through SQLcl saved connection dba_ai_conn
# (wallet); never SYS/SYSTEM; no plaintext.
#
# The SQL REFUSES high-risk grants (DBA, ALL PRIVILEGES, GRANT ANY *, SYSDBA/SYSOPER,
# BECOME USER, ALTER SYSTEM/DATABASE, CREATE/ALTER/DROP USER, ...). Those go through
# references/runbooks.md#privileged-grant (T3).
#
# Reversibility: every GRANT has an exact inverse via --operation revoke. Idempotent:
# already-granted GRANT -> no-op; already-absent REVOKE -> no-op.
#
# Usage:
#   grant_access.sh --grantee APP_RO --type role|syspriv --name APP_READONLY \
#                   [--operation grant|revoke] [--with-admin] [--execute]
#
# Options:
#   --grantee NAME   user or role to receive/lose the access (required)
#   --type T         role | syspriv (required)
#   --name N         role name or system privilege (required)
#   --operation OP   grant | revoke (default grant)
#   --with-admin     add WITH ADMIN OPTION on a grant (default off)
#   --execute        actually act (otherwise dry-run preview)
#   --dry-run        force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="access-request"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "standard access request (grant/revoke pre-approved bundle) ; --dry-run default ; --execute to act"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

GRANTEE=""; PTYPE=""; PNAME=""; OPERATION="grant"; WITH_ADMIN="N"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --grantee)    GRANTEE="${2:?}"; shift 2 ;;
    --type)       PTYPE="${2:?}"; shift 2 ;;
    --name)       PNAME="${2:?}"; shift 2 ;;
    --operation)  OPERATION="${2:?}"; shift 2 ;;
    --with-admin) WITH_ADMIN="Y"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$# ]{0,127}$'; }

if [ -z "$GRANTEE" ] || ! printf '%s' "$GRANTEE" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --grantee is required and must be a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --grantee"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$PTYPE" | tr '[:upper:]' '[:lower:]')" in
  role)    PTYPE_SQL="ROLE" ;;
  syspriv) PTYPE_SQL="SYSPRIV" ;;
  *) echo "ERROR: --type must be role|syspriv." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --type"
     exit "$EX_USAGE" ;;
esac
if [ -z "$PNAME" ] || ! valid_ident "$PNAME"; then
  echo "ERROR: --name is required and must be a role name or system privilege." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --name"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$OPERATION" | tr '[:upper:]' '[:lower:]')" in
  grant)  OP_SQL="GRANT" ;;
  revoke) OP_SQL="REVOKE" ;;
  *) echo "ERROR: --operation must be grant|revoke." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --operation"
     exit "$EX_USAGE" ;;
esac

PNAME_UC="$(printf '%s' "$PNAME" | tr '[:lower:]' '[:upper:]')"
DEFINES="GRANTEE=$GRANTEE
DEFINE PRIV_TYPE=$PTYPE_SQL
DEFINE PRIV_NAME=$PNAME_UC
DEFINE OPERATION=$OP_SQL
DEFINE WITH_ADMIN=$WITH_ADMIN"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $OP_SQL $PTYPE_SQL $PNAME_UC <-> \"$GRANTEE\"$([ "$WITH_ADMIN" = Y ] && echo ' WITH ADMIN OPTION') -----" >&2
  echo "(high-risk grants are refused by the SQL and routed to references/runbooks.md#privileged-grant)" >&2
  echo "(idempotent: already-granted grant / already-absent revoke -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop grantee="$GRANTEE" type="$PTYPE_SQL" name="$PNAME_UC" op="$OP_SQL" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: grantee exists as a user or role (the SQL re-checks too).
ga_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT 1 FROM dual WHERE EXISTS (SELECT 1 FROM dba_users WHERE username=UPPER('$GRANTEE') UNION ALL SELECT 1 FROM dba_roles WHERE role=UPPER('$GRANTEE'));" \
    | grep -Eq '(^| )1( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "grantee $GRANTEE exists" -- ga_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/grant_access.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" grantee="$GRANTEE" name="$PNAME_UC" op="$OP_SQL" -- "access request failed (or high-risk refused)"
  exit "$EX_GENERAL"
fi

# Postcheck: grant present after GRANT / absent after REVOKE.
ga_postcheck() {
  local out present
  if [ "$PTYPE_SQL" = "ROLE" ]; then
    out="$(connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM dba_role_privs WHERE grantee=UPPER('$GRANTEE') AND granted_role=UPPER('$PNAME_UC');")"
  else
    out="$(connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM dba_sys_privs WHERE grantee=UPPER('$GRANTEE') AND privilege=UPPER('$PNAME_UC');")"
  fi
  present=$(printf '%s' "$out" | grep -Eo '(^| )[0-9]+( |$)' | tr -d ' ' | head -1)
  if [ "$OP_SQL" = "GRANT" ]; then [ "${present:-0}" -ge 1 ]; else [ "${present:-0}" -eq 0 ]; fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "post-$OP_SQL state for $GRANTEE" -- ga_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok grantee="$GRANTEE" type="$PTYPE_SQL" name="$PNAME_UC" op="$OP_SQL" -- "standard access request fulfilled"
exit "$EX_OK"
