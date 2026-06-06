#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; apply=T2 (--dry-run default ; --execute)
#
# Profile creation & management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet); never SYS/SYSTEM.
#
# Subcommands:
#   list [--profile NAME]   (T1, OBSERVE) print password limits per profile + assigned-
#                           user counts. Read-only; doubles as the apply preview/postcheck.
#   apply --profile NAME    (T2, REVERSIBLE) CREATE-or-ALTER a profile; each provided
#                           limit is set only if it DIFFERS (idempotent: all-match -> noop).
#                           Reverse by re-applying prior values. --dry-run default.
#
# Limit options for apply (any subset; omitted limits are left untouched):
#   --failed-login-attempts N      --password-life-time DAYS
#   --password-reuse-max N         --password-reuse-time DAYS
#   --password-lock-time DAYS      --password-grace-time DAYS
#   --password-verify-func FN      (function name | NULL | DEFAULT)
#   --sessions-per-user N          --inactive-account-time DAYS
#   (each accepts an integer, UNLIMITED, or DEFAULT as appropriate)
#
# Usage:
#   profile_manage.sh list --profile APP_PROFILE
#   profile_manage.sh apply --profile APP_PROFILE --failed-login-attempts 10 \
#       --password-life-time 90 --password-verify-func ODB_VERIFY_PASSWORD --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,34p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|apply) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|apply)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

PROFILE=""
FLA="SKIP"; PLT="SKIP"; PRM="SKIP"; PRT="SKIP"; PLOCK="SKIP"; PGT="SKIP"
PVF="SKIP"; SPU="SKIP"; IAT="SKIP"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --profile)                PROFILE="${2:?}"; shift 2 ;;
    --failed-login-attempts)  FLA="${2:?}"; shift 2 ;;
    --password-life-time)     PLT="${2:?}"; shift 2 ;;
    --password-reuse-max)     PRM="${2:?}"; shift 2 ;;
    --password-reuse-time)    PRT="${2:?}"; shift 2 ;;
    --password-lock-time)     PLOCK="${2:?}"; shift 2 ;;
    --password-grace-time)    PGT="${2:?}"; shift 2 ;;
    --password-verify-func)   PVF="${2:?}"; shift 2 ;;
    --sessions-per-user)      SPU="${2:?}"; shift 2 ;;
    --inactive-account-time)  IAT="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "profile inventory (read-only)"
  LIST_PROFILE="_ALL_"
  if [ -n "$PROFILE" ]; then
    valid_ident "$PROFILE" || { echo "ERROR: --profile not a valid identifier." >&2; exit "$EX_USAGE"; }
    LIST_PROFILE="$PROFILE"
  fi
  if ! connect_db "$SKILL" "profile-list" "DEFINE PROFILE_NAME=$LIST_PROFILE
@$SQL_DIR/profile_list.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "profile-list" "$TIER" false ok profile="${PROFILE:-_ALL_}" -- "profile inventory produced"
  exit "$EX_OK"
fi

# ============================ APPLY (T2) ===================================
TIER="T2"
TASK="profile-apply"
print_banner "$TIER" "REVERSIBLE" "create/alter profile ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$PROFILE" ] || ! valid_ident "$PROFILE"; then
  echo "ERROR: --profile is required and must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --profile"
  exit "$EX_USAGE"
fi

DEFINES="PROFILE_NAME=$PROFILE
DEFINE FAILED_LOGIN_ATTEMPTS=$FLA
DEFINE PASSWORD_LIFE_TIME=$PLT
DEFINE PASSWORD_REUSE_MAX=$PRM
DEFINE PASSWORD_REUSE_TIME=$PRT
DEFINE PASSWORD_LOCK_TIME=$PLOCK
DEFINE PASSWORD_GRACE_TIME=$PGT
DEFINE PASSWORD_VERIFY_FUNC=$PVF
DEFINE SESSIONS_PER_USER=$SPU
DEFINE INACTIVE_ACCOUNT_TIME=$IAT"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE-or-ALTER PROFILE \"$PROFILE\" with the supplied limits (others untouched) -----" >&2
  echo "(idempotent: limits already matching are skipped; an all-matching profile is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop profile="$PROFILE" -- "dry-run preview; --execute to apply"
  exit "$EX_OK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/profile_apply.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" profile="$PROFILE" -- "profile apply failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the profile now exists.
pa_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT DISTINCT profile FROM dba_profiles WHERE profile = UPPER('$PROFILE');" \
    | grep -qi "$PROFILE"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "profile $PROFILE exists" -- pa_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok profile="$PROFILE" -- "profile limits ensured"
exit "$EX_OK"
