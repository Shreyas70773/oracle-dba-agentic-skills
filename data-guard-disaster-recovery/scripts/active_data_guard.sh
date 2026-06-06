#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# active_data_guard.sh - Enable or disable Active Data Guard (real-time query) on a
# PHYSICAL STANDBY for Oracle 19c & 23ai, EE. Reversible by design:
#   enable   -> OPEN READ ONLY + real-time Redo Apply (Active Data Guard)
#   disable  -> back to classic MOUNTED + managed recovery
# Both directions are fully reversible and IDEMPOTENT (already-in-state -> noop).
# In-DB statements run through the SQLcl saved connection dba_ai_conn (wallet).
#
#   --dry-run (DEFAULT) connect, report current role/open-mode, change NOTHING.
#   --execute           precheck (role=PHYSICAL STANDBY) -> apply -> postcheck.
#
# This is NOT a switchover/failover and NOT a structural rebuild - it only toggles
# the open mode + apply of an EXISTING standby, which Data Guard fully supports
# reversing. The DEEP architecture/setup of Active Data Guard (licensing, far-sync,
# read-mostly app routing) lives in references/runbooks.md#active-dg.
#
# LICENSING: Active Data Guard is a separately licensed EE option. Enabling it on a
# standby that is not licensed is a compliance issue, NOT a technical one - confirm
# licensing before --execute. This script warns; it does not enforce licensing.
#
# Secrets: wallet only. No SYSDBA, no plaintext. 19c & 23ai: identical statements.
#
# Usage:
#   active_data_guard.sh enable  [--execute]
#   active_data_guard.sh disable [--execute]

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

TIER="T2"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  enable|disable) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected enable|disable)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
for a in "$@"; do
  case "$a" in
    --execute|--dry-run) : ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$a'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "Active Data Guard $SUBCMD ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ "$SUBCMD" = "enable" ]; then
  SQL_FILE="$SQL_DIR/active_dg_enable.sql"
  TASK="adg-enable"
  DESIRED="READ ONLY WITH APPLY"
  echo "********************************************************************************" >&2
  echo "LICENSING: Active Data Guard (real-time query on an OPEN standby) is a separately" >&2
  echo "           licensed EE option. Confirm your site is licensed BEFORE --execute."   >&2
  echo "********************************************************************************" >&2
else
  SQL_FILE="$SQL_DIR/active_dg_disable.sql"
  TASK="adg-disable"
  DESIRED="MOUNTED"
fi

# Read current role/open_mode through the sanctioned helper (redacted output).
current_state() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF
SELECT 'ROLE='||database_role||' OPEN='||open_mode FROM v\$database;"
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] current state -----" >&2
  current_state >&2 || true
  echo "----- [dry-run] would run: @$SQL_FILE  (target open_mode -> $DESIRED) -----" >&2
  echo "(idempotent: if already in the target state, the action is a no-op; fully reversible)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to $SUBCMD Active Data Guard"
  exit "$EX_OK"
fi

# Precheck: role must be PHYSICAL STANDBY (never toggle a primary).
adg_precheck() {
  current_state | grep -q 'ROLE=PHYSICAL STANDBY'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "role is PHYSICAL STANDBY" -- adg_precheck; then
  echo "ERROR: this database is not a PHYSICAL STANDBY; refusing to toggle Active Data Guard." >&2
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "Active Data Guard $SUBCMD failed"
  exit "$EX_GENERAL"
fi

# Postcheck: open_mode reached the desired target.
adg_postcheck() {
  current_state | grep -q "OPEN=$DESIRED"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "open_mode is $DESIRED" -- adg_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false "active_dg_$SUBCMD" 1
log_event "$SKILL" "$TASK" "$TIER" false ok target_open_mode="$DESIRED" -- "Active Data Guard $SUBCMD complete and verified"
exit "$EX_OK"
