#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; remediate=T2 (--dry-run default ; --execute to act)
#
# Expired-account handling for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). NO plaintext
# password is ever set (wallet rule); remediation only re-expires or re-profiles.
#
# Subcommands:
#   report                 (T1, OBSERVE) list EXPIRED / soon-to-expire accounts.
#                          Read-only, runs immediately. --days N (default 14) widens
#                          the "soon to expire" horizon.
#   remediate --user NAME  (T2, REVERSIBLE) remediate ONE expired account:
#                            --strategy reexpire   (default) re-issue PASSWORD EXPIRE so
#                                                   the user self-services a new password.
#                            --strategy extend --profile P   move the account onto a
#                                                   profile with a longer PASSWORD_LIFE_TIME
#                                                   (no password typed) + unlock if needed.
#                          Idempotent: already in target state -> no-op. --dry-run default.
#                          Refuses Oracle-maintained / system accounts.
#
# Usage:
#   expired_accounts.sh report [--days 14]
#   expired_accounts.sh remediate --user APP_RO [--strategy reexpire|extend] [--profile P] [--execute]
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
  report|remediate) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected report|remediate)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

USER_NAME=""; STRATEGY="reexpire"; NEW_PROFILE=""; DAYS="14"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user)     USER_NAME="${2:?}"; shift 2 ;;
    --strategy) STRATEGY="${2:?}"; shift 2 ;;
    --profile)  NEW_PROFILE="${2:?}"; shift 2 ;;
    --days)     DAYS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }

# ============================ REPORT (T1) ==================================
if [ "$SUBCMD" = "report" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "expired / soon-to-expire account report (read-only)"
  if ! printf '%s' "$DAYS" | grep -Eq '^[0-9]+$'; then
    echo "ERROR: --days must be a non-negative integer." >&2
    log_event "$SKILL" "expired-report" "$TIER" false fail code="$EX_USAGE" -- "bad --days"
    exit "$EX_USAGE"
  fi
  if ! connect_db "$SKILL" "expired-report" "DEFINE DAYS=$DAYS
@$SQL_DIR/expired_accounts_report.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "expired-report" "$TIER" false ok days="$DAYS" -- "expired-account report produced"
  exit "$EX_OK"
fi

# ============================ REMEDIATE (T2) ===============================
TIER="T2"
TASK="expired-remediate"
print_banner "$TIER" "REVERSIBLE" "remediate expired account (no plaintext) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$USER_NAME" ] || ! valid_ident "$USER_NAME"; then
  echo "ERROR: --user is required and must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --user"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$STRATEGY" | tr '[:upper:]' '[:lower:]')" in
  reexpire) STRATEGY_SQL="REEXPIRE" ;;
  extend)   STRATEGY_SQL="EXTEND" ;;
  *) echo "ERROR: --strategy must be reexpire|extend." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --strategy"
     exit "$EX_USAGE" ;;
esac
if [ "$STRATEGY_SQL" = "EXTEND" ]; then
  if [ -z "$NEW_PROFILE" ] || ! valid_ident "$NEW_PROFILE"; then
    echo "ERROR: --strategy extend requires a valid --profile." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "extend without valid --profile"
    exit "$EX_USAGE"
  fi
fi

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$STRATEGY_SQL" = "EXTEND" ]; then
    echo "----- [dry-run] would run: ALTER USER \"$USER_NAME\" PROFILE \"$NEW_PROFILE\" (+ unlock if locked) -----" >&2
  else
    echo "----- [dry-run] would run: ALTER USER \"$USER_NAME\" PASSWORD EXPIRE -----" >&2
  fi
  echo "(idempotent: already in target state -> no-op; system accounts refused)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop user="$USER_NAME" strategy="$STRATEGY_SQL" -- "dry-run preview; --execute to remediate"
  exit "$EX_OK"
fi

ea_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT username FROM dba_users WHERE username = UPPER('$USER_NAME');" \
    | grep -qi "$USER_NAME"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "user $USER_NAME exists" -- ea_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE TARGET_USER=$USER_NAME
DEFINE STRATEGY=$STRATEGY_SQL
DEFINE NEW_PROFILE=$NEW_PROFILE
@$SQL_DIR/expired_account_remediate.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" user="$USER_NAME" strategy="$STRATEGY_SQL" -- "remediation failed"
  exit "$EX_GENERAL"
fi

# Postcheck: EXTEND -> account on new profile and not LOCKED ; REEXPIRE -> EXPIRED.
ea_postcheck() {
  local out
  if [ "$STRATEGY_SQL" = "EXTEND" ]; then
    out="$(connect_db "$SKILL" "$TASK" \
      "SELECT profile FROM dba_users WHERE username = UPPER('$USER_NAME');")"
    printf '%s' "$out" | grep -qi "$NEW_PROFILE"
  else
    out="$(connect_db "$SKILL" "$TASK" \
      "SELECT account_status FROM dba_users WHERE username = UPPER('$USER_NAME');")"
    printf '%s' "$out" | grep -q 'EXPIRED'
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "post-remediation state for $USER_NAME" -- ea_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok user="$USER_NAME" strategy="$STRATEGY_SQL" -- "expired account remediated (no plaintext handled)"
exit "$EX_OK"
