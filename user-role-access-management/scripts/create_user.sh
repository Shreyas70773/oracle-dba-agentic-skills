#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create a database user for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). The
# account is created WALLET/EXTERNAL/GLOBAL identified -> NO plaintext password is
# ever set, passed, or logged. Created ACCOUNT LOCK; the access-request flow unlocks
# and grants once approved.
#
# Reversibility: a freshly created user is removed via the T3 DROP USER runbook
# (references/runbooks.md#drop-user) -- creation itself is the reversible direction.
# Idempotent: an already-existing user -> no-op (exit 0).
#
# Usage:
#   create_user.sh --user APP_RO --default-ts USERS --temp-ts TEMP \
#                  [--quota UNLIMITED] [--profile DEFAULT] \
#                  [--auth wallet|external|global] [--ext-name '<DN or OS name>'] [--execute]
#
# Options:
#   --user NAME          username to create (required)
#   --default-ts NAME    default tablespace (default USERS)
#   --temp-ts NAME       temporary tablespace (default TEMP)
#   --quota VAL          quota on default ts (UNLIMITED or e.g. 100M; default none)
#   --profile NAME       profile (default DEFAULT)
#   --auth TYPE          wallet|external|global (default wallet)
#   --ext-name STR       external/global identity (DN for global; OS name for external)
#   --execute            actually create (otherwise dry-run preview only)
#   --dry-run            force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="user-create"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "create database user ; --dry-run default ; --execute to act"

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

USER_NAME=""; DEF_TS="USERS"; TEMP_TS="TEMP"; QUOTA=""; PROFILE="DEFAULT"
AUTH="wallet"; EXT_NAME=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user)        USER_NAME="${2:?}"; shift 2 ;;
    --default-ts)  DEF_TS="${2:?}"; shift 2 ;;
    --temp-ts)     TEMP_TS="${2:?}"; shift 2 ;;
    --quota)       QUOTA="${2:?}"; shift 2 ;;
    --profile)     PROFILE="${2:?}"; shift 2 ;;
    --auth)        AUTH="${2:?}"; shift 2 ;;
    --ext-name)    EXT_NAME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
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
case "$(printf '%s' "$AUTH" | tr '[:upper:]' '[:lower:]')" in
  wallet|external|global) : ;;
  *) echo "ERROR: --auth must be wallet|external|global." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --auth"
     exit "$EX_USAGE" ;;
esac
# never accept plaintext-credential patterns anywhere
if printf '%s %s %s' "$USER_NAME" "$EXT_NAME" "$QUOTA" | grep -Eqi 'identified by|password=|/[^ ]+@'; then
  echo "ERROR: plaintext-credential pattern rejected; secrets resolve from the wallet only." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret rejected"
  exit "$EX_SECRET"
fi

AUTH_UC="$(printf '%s' "$AUTH" | tr '[:lower:]' '[:upper:]')"
DEFINES="NEW_USER=$USER_NAME
DEFINE DEF_TS=$DEF_TS
DEFINE TEMP_TS=$TEMP_TS
DEFINE QUOTA=$QUOTA
DEFINE PROFILE=$PROFILE
DEFINE AUTHTYPE=$AUTH_UC
DEFINE EXTNAME=$EXT_NAME"

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE USER \"$USER_NAME\" ($AUTH_UC auth) DEFAULT TS=$DEF_TS TEMP=$TEMP_TS QUOTA=${QUOTA:-none} PROFILE=$PROFILE ACCOUNT LOCK -----" >&2
  echo "(idempotent: if the user already exists, this is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop user="$USER_NAME" auth="$AUTH_UC" -- "dry-run preview; --execute to create user"
  exit "$EX_OK"
fi

# ---- execute ----
# Precheck: the named tablespaces exist (read-only via connect_db).
uc_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name IN (UPPER('$DEF_TS'),UPPER('$TEMP_TS'));" \
    | grep -Eq '(^| )2( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "default/temp tablespaces exist" -- uc_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/create_user.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" user="$USER_NAME" -- "create user failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the user now exists.
uc_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT username FROM dba_users WHERE username = UPPER('$USER_NAME');" \
    | grep -qi "$USER_NAME"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "user $USER_NAME exists" -- uc_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok user="$USER_NAME" auth="$AUTH_UC" -- "user ensured (account LOCK; grant/unlock via access-request flow)"
exit "$EX_OK"
