#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | review=T1 read-only ; grant/revoke=T2 (--dry-run default ; --execute)
#
# System / object / role privilege management for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. In-DB work runs through SQLcl saved connection
# dba_ai_conn (wallet); never SYS/SYSTEM; no plaintext. dba_ai_conn must itself hold
# the privilege WITH ADMIN OPTION (or be the object's grantor) to delegate it.
#
# Subcommands:
#   review [--grantee NAME]   (T1, OBSERVE) read-only privilege inventory for a grantee
#                             (or all grantees). Doubles as the grant/revoke preview.
#   grant  ...                (T2, REVERSIBLE) GRANT a SYS/OBJ/ROLE privilege. Idempotent.
#   revoke ...                (T2, REVERSIBLE) the exact inverse REVOKE. Idempotent.
#
# Privilege selectors (grant/revoke):
#   --kind sys|obj|role       privilege class (required)
#   --name PRIV               privilege or role name, e.g. 'CREATE SESSION' / SELECT / DBA
#   --grantee NAME            user or role to receive/lose it (required)
#   --object OWNER.OBJ        only for --kind obj (e.g. HR.EMPLOYEES)
#   --admin                   WITH ADMIN OPTION (grant of sys/role)   [grant only]
#   --grant-option            WITH GRANT OPTION (grant of obj)        [grant only]
#   --execute                 actually act (otherwise dry-run preview)
#   --dry-run                 force preview (default)
#
# NOTE: this T2 path REFUSES DBA-class / control-plane grants (DBA, PDB_DBA, CDB_DBA,
#   ALL PRIVILEGES, SYSDBA/SYSOPER/SYS*, GRANT ANY *, any "* ANY *" privilege, ALTER
#   SYSTEM/DATABASE, CREATE/ALTER/DROP USER, BECOME USER, AUDIT SYSTEM, EXEMPT ACCESS
#   POLICY) on grant. The SQL raises an error and routes them to the audited Tier-3 path
#   references/runbooks.md#privileged-grant (human approval token required). revoke is not
#   blocked (de-escalation is always safe).
#
# Usage:
#   grant_privilege.sh review --grantee APP_RO
#   grant_privilege.sh grant  --kind sys  --name 'CREATE SESSION' --grantee APP_RO --execute
#   grant_privilege.sh grant  --kind obj  --name SELECT --object HR.EMPLOYEES --grantee APP_RO --execute
#   grant_privilege.sh revoke --kind role --name APP_READONLY --grantee APP_RO --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  review|grant|revoke) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected review|grant|revoke)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

KIND=""; PNAME=""; GRANTEE=""; OBJECT="_NONE_"; ADMIN_OPT="N"; GRANT_OPT="N"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --kind)         KIND="${2:?}"; shift 2 ;;
    --name)         PNAME="${2:?}"; shift 2 ;;
    --grantee)      GRANTEE="${2:?}"; shift 2 ;;
    --object)       OBJECT="${2:?}"; shift 2 ;;
    --admin)        ADMIN_OPT="Y"; shift ;;
    --grant-option) GRANT_OPT="Y"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident()    { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
valid_privname() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$# ]{0,127}$'; }
valid_object()   { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}\.[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ REVIEW (T1) ==================================
if [ "$SUBCMD" = "review" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "privilege inventory (read-only)"
  REVIEW_GRANTEE="_ALL_"
  if [ -n "$GRANTEE" ]; then
    valid_ident "$GRANTEE" || { echo "ERROR: --grantee not a valid identifier." >&2; exit "$EX_USAGE"; }
    REVIEW_GRANTEE="$GRANTEE"
  fi
  if ! connect_db "$SKILL" "priv-review" "DEFINE GRANTEE=$REVIEW_GRANTEE
@$SQL_DIR/privilege_review.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "priv-review" "$TIER" false ok grantee="${GRANTEE:-_ALL_}" -- "privilege review produced"
  exit "$EX_OK"
fi

# ============================ GRANT / REVOKE (T2) ==========================
TIER="T2"
TASK="priv-$SUBCMD"
print_banner "$TIER" "REVERSIBLE" "$SUBCMD privilege/role ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

case "$(printf '%s' "$KIND" | tr '[:upper:]' '[:lower:]')" in
  sys)  KIND_SQL="SYS" ;;
  obj)  KIND_SQL="OBJ" ;;
  role) KIND_SQL="ROLE" ;;
  *) echo "ERROR: --kind must be sys|obj|role." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --kind"
     exit "$EX_USAGE" ;;
esac
if [ -z "$GRANTEE" ] || ! valid_ident "$GRANTEE"; then
  echo "ERROR: --grantee is required and must be a valid identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --grantee"
  exit "$EX_USAGE"
fi
if [ -z "$PNAME" ] || ! valid_privname "$PNAME"; then
  echo "ERROR: --name is required and must be a privilege or role name." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --name"
  exit "$EX_USAGE"
fi
if [ "$KIND_SQL" = "OBJ" ]; then
  if ! valid_object "$OBJECT"; then
    echo "ERROR: --kind obj requires --object OWNER.OBJECT." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --object"
    exit "$EX_USAGE"
  fi
fi

PNAME_UC="$(printf '%s' "$PNAME" | tr '[:lower:]' '[:upper:]')"
SQL_FILE="grant_privilege.sql"; [ "$SUBCMD" = "revoke" ] && SQL_FILE="revoke_privilege.sql"
DEFINES="GRANT_KIND=$KIND_SQL
DEFINE PRIV_NAME=$PNAME_UC
DEFINE OBJ_NAME=$OBJECT
DEFINE GRANTEE=$GRANTEE
DEFINE ADMIN_OPT=$ADMIN_OPT
DEFINE GRANT_OPT=$GRANT_OPT"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $SUBCMD $KIND_SQL $PNAME_UC$([ "$KIND_SQL" = OBJ ] && echo " ON $OBJECT") <-> \"$GRANTEE\" -----" >&2
  echo "(idempotent: already-held grant / already-absent revoke -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop kind="$KIND_SQL" name="$PNAME_UC" grantee="$GRANTEE" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: grantee exists.
gp_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT 1 FROM dual WHERE EXISTS (SELECT 1 FROM dba_users WHERE username=UPPER('$GRANTEE') UNION ALL SELECT 1 FROM dba_roles WHERE role=UPPER('$GRANTEE'));" \
    | grep -Eq '(^| )1( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "grantee $GRANTEE exists" -- gp_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" kind="$KIND_SQL" name="$PNAME_UC" grantee="$GRANTEE" -- "$SUBCMD failed"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok kind="$KIND_SQL" name="$PNAME_UC" grantee="$GRANTEE" -- "privilege $SUBCMD applied"
exit "$EX_OK"
