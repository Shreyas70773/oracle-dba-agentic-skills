#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Reset a user's password for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet).
#
# SECURITY (load-bearing): this NEVER types a plaintext password. Two safe modes:
#   --mode expire        ALTER USER ... PASSWORD EXPIRE -> user sets new pw at next
#                        login. The default. Reversible and leaks no secret.
#   --mode wallet-rotate For wallet/external accounts: unlock + clear expiry so the
#                        rotated wallet credential works. The secret is rotated in the
#                        Oracle Wallet OUT OF BAND, never here.
#
# Reversibility: EXPIRE is reversed when the user sets a new password (or by re-issuing
#   against the prior profile). WALLET_ROTATE is reversed by rotating the wallet back.
# Idempotent: already in the requested post-state -> no-op (exit 0).
#
# Usage:
#   reset_password.sh --user APP_RO [--mode expire|wallet-rotate] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="password-reset"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "reset password (expire / wallet-rotate; no plaintext) ; --dry-run default ; --execute to act"

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

USER_NAME=""; MODE="expire"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user) USER_NAME="${2:?}"; shift 2 ;;
    --mode) MODE="${2:?}"; shift 2 ;;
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
case "$MODE" in
  expire)        MODE_SQL="EXPIRE" ;;
  wallet-rotate) MODE_SQL="WALLET_ROTATE" ;;
  *) echo "ERROR: --mode must be expire|wallet-rotate." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --mode"
     exit "$EX_USAGE" ;;
esac
# Refuse any plaintext-credential pattern outright.
if printf '%s' "$*" | grep -Eqi 'identified by|password=|/[^ ]+@'; then
  echo "ERROR: plaintext-credential pattern rejected; reset uses expire/wallet-rotate only." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret rejected"
  exit "$EX_SECRET"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  if [ "$MODE_SQL" = "EXPIRE" ]; then
    echo "----- [dry-run] would run: ALTER USER \"$USER_NAME\" PASSWORD EXPIRE -----" >&2
  else
    echo "----- [dry-run] would run: ALTER USER \"$USER_NAME\" ACCOUNT UNLOCK (then rotate the wallet secret out of band) -----" >&2
  fi
  echo "(idempotent: if already in the target state, this is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop user="$USER_NAME" mode="$MODE_SQL" -- "dry-run preview; --execute to reset"
  exit "$EX_OK"
fi

# Precheck: the user exists.
rp_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT username FROM dba_users WHERE username = UPPER('$USER_NAME');" \
    | grep -qi "$USER_NAME"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "user $USER_NAME exists" -- rp_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE TARGET_USER=$USER_NAME
DEFINE MODE=$MODE_SQL
@$SQL_DIR/reset_password.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" user="$USER_NAME" mode="$MODE_SQL" -- "password reset failed"
  exit "$EX_GENERAL"
fi

# Postcheck: EXPIRE -> account_status reflects EXPIRED ; WALLET_ROTATE -> not LOCKED.
rp_postcheck() {
  local out
  out="$(connect_db "$SKILL" "$TASK" \
    "SELECT account_status FROM dba_users WHERE username = UPPER('$USER_NAME');")"
  if [ "$MODE_SQL" = "EXPIRE" ]; then
    printf '%s' "$out" | grep -q 'EXPIRED'
  else
    ! printf '%s' "$out" | grep -q 'LOCKED'
  fi
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "post-reset state for $USER_NAME" -- rp_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok user="$USER_NAME" mode="$MODE_SQL" -- "password reset applied (no plaintext handled)"
exit "$EX_OK"
