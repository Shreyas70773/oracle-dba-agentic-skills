#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Password policy / verify-function enforcement for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Installs (CREATE OR REPLACE) a PL/SQL password
# complexity verify function via SQLcl saved connection dba_ai_conn (wallet). The
# connecting schema must be a privileged security schema (granted out of band, NOT SYS).
# Attaching the function to a profile is done separately by profile_manage.sh
# (--password-verify-func <name>).
#
# Reversibility: detach via profile_manage.sh (set PASSWORD_VERIFY_FUNCTION NULL/DEFAULT);
# DROP FUNCTION is the T3 escalation (references/runbooks.md#privileged-grant). Idempotent:
# CREATE OR REPLACE simply refreshes the body; re-running converges.
#
# Usage:
#   password_policy.sh [--func ODB_VERIFY_PASSWORD] [--min-length 12] [--execute]
#
# Options:
#   --func NAME       verify function name (default ODB_VERIFY_PASSWORD)
#   --min-length N    minimum password length the function enforces (default 12)
#   --execute         actually install (otherwise dry-run preview)
#   --dry-run         force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="password-policy"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "install password verify function ; --dry-run default ; --execute to act"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

FUNC="ODB_VERIFY_PASSWORD"; MIN_LEN="12"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --func)       FUNC="${2:?}"; shift 2 ;;
    --min-length) MIN_LEN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if ! printf '%s' "$FUNC" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --func '$FUNC' is not a valid PL/SQL identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --func"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$MIN_LEN" | grep -Eq '^[0-9]+$' || [ "$MIN_LEN" -lt 8 ]; then
  echo "ERROR: --min-length must be an integer >= 8." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --min-length"
  exit "$EX_USAGE"
fi

FUNC_UC="$(printf '%s' "$FUNC" | tr '[:lower:]' '[:upper:]')"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE OR REPLACE FUNCTION $FUNC_UC (min length $MIN_LEN; class + history rules) -----" >&2
  echo "(idempotent: CREATE OR REPLACE refreshes the body; attach to a profile via profile_manage.sh)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop func="$FUNC_UC" min_length="$MIN_LEN" -- "dry-run preview; --execute to install"
  exit "$EX_OK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE VERIFY_FUNC=$FUNC_UC
DEFINE MIN_LENGTH=$MIN_LEN
@$SQL_DIR/password_verify_function.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" func="$FUNC_UC" -- "verify function install failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the function compiled VALID.
pp_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT status FROM user_objects WHERE object_type='FUNCTION' AND object_name=UPPER('$FUNC_UC');" \
    | grep -q 'VALID'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "verify function $FUNC_UC is VALID" -- pp_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok func="$FUNC_UC" min_length="$MIN_LEN" -- "password verify function installed; attach via profile_manage.sh"
exit "$EX_OK"
