#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Lock or unlock a database account for Oracle 19c & 23ai, EE, single_instance /
# Data Guard. In-DB work runs through SQLcl saved connection dba_ai_conn (wallet).
#
# Both directions are reversible (LOCK <-> UNLOCK). The SQL refuses to act on
# Oracle-maintained / system accounts (SYS, SYSTEM, ORACLE_MAINTAINED='Y') so a
# platform account is never locked out by mistake.
# Idempotent: already in the requested state -> no-op (exit 0).
#
# Usage:
#   lock_unlock_account.sh --user APP_RO --action lock|unlock [--execute]
#
# Options:
#   --user NAME     username to lock/unlock (required)
#   --action ACT    lock | unlock (required)
#   --execute       actually act (otherwise dry-run preview only)
#   --dry-run       force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="account-lock-unlock"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "lock/unlock account ; --dry-run default ; --execute to act"

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

USER_NAME=""; ACTION=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user)   USER_NAME="${2:?}"; shift 2 ;;
    --action) ACTION="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$USER_NAME" ]; then
  echo "ERROR: --user is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --user"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$USER_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --user '$USER_NAME' is not a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid username"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$ACTION" | tr '[:upper:]' '[:lower:]')" in
  lock)   ACTION_SQL="LOCK" ;;
  unlock) ACTION_SQL="UNLOCK" ;;
  *) echo "ERROR: --action must be lock|unlock." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --action"
     exit "$EX_USAGE" ;;
esac

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: ALTER USER \"$USER_NAME\" ACCOUNT $ACTION_SQL -----" >&2
  echo "(idempotent: if already in the target state, this is a no-op; system accounts are refused)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop user="$USER_NAME" action="$ACTION_SQL" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# Precheck: the user exists.
lu_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT username FROM dba_users WHERE username = UPPER('$USER_NAME');" \
    | grep -qi "$USER_NAME"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "user $USER_NAME exists" -- lu_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE TARGET_USER=$USER_NAME
DEFINE ACTION=$ACTION_SQL
@$SQL_DIR/lock_unlock_account.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" user="$USER_NAME" action="$ACTION_SQL" -- "lock/unlock failed"
  exit "$EX_GENERAL"
fi

# Postcheck: account_status reflects the requested state.
lu_postcheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" \
    "SELECT account_status FROM dba_users WHERE username = UPPER('$USER_NAME');")"
  if [ "$ACTION_SQL" = "LOCK" ]; then
    printf '%s' "$out" | grep -q 'LOCKED'
  else
    ! printf '%s' "$out" | grep -q 'LOCKED'
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "post-$ACTION_SQL state for $USER_NAME" -- lu_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok user="$USER_NAME" action="$ACTION_SQL" -- "account $ACTION_SQL applied"
exit "$EX_OK"
