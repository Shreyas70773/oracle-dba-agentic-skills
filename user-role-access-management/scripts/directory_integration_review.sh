#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only directory-integration / proxy review (pre-flight + verify)
#
# Read-only companion for the TIER-3 directory-integration runbooks (proxy authentication,
# Centrally Managed Users / LDAP / AD, Enterprise User Security). The SETUP of each is
# T3 and lives in references/runbooks.md (#proxy-auth, #cmu, #eus); this script only
# DISCOVERS current state for pre-flight and verifies state after a human-driven change.
# No DML/DDL. In-DB work runs through SQLcl saved connection dba_ai_conn (wallet).
# Runs immediately (no --execute). Valid on Oracle 19c & 23ai, single_instance / DG.
#
# Subcommands (which read-only review to run):
#   proxy   -> sql/proxy_auth_review.sql               (proxy authentication inventory)
#   cmu     -> sql/centrally_managed_users_review.sql  (CMU / LDAP / AD integration)
#   eus     -> sql/enterprise_user_security_review.sql (EUS / OID / OUD status)
#   all     -> run all three (default)
#
# Usage:
#   directory_integration_review.sh [proxy|cmu|eus|all]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

WHICH="${1:-all}"
case "$WHICH" in
  proxy|cmu|eus|all) : ;;
  -h|--help) usage; exit "$EX_OK" ;;
  *) echo "ERROR: unknown argument '$WHICH' (expected proxy|cmu|eus|all)." >&2; usage; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "OBSERVE" "directory-integration / proxy review (read-only; setup is T3 -> runbooks)"

run_review() {
  # run_review <task-id> <sqlfile>
  local task="$1"; local file="$2"
  if ! connect_db "$SKILL" "$task" "@$SQL_DIR/$file"; then
    log_event "$SKILL" "$task" "$TIER" false fail code="$EX_CONNECT" -- "review failed to run"
    return "$EX_CONNECT"
  fi
  log_event "$SKILL" "$task" "$TIER" false ok -- "review produced"
  return "$EX_OK"
}

rc="$EX_OK"
case "$WHICH" in
  proxy) run_review "proxy-review" "proxy_auth_review.sql" || rc=$? ;;
  cmu)   run_review "cmu-review"   "centrally_managed_users_review.sql" || rc=$? ;;
  eus)   run_review "eus-review"   "enterprise_user_security_review.sql" || rc=$? ;;
  all)
    run_review "proxy-review" "proxy_auth_review.sql" || rc=$?
    run_review "cmu-review"   "centrally_managed_users_review.sql" || rc=$?
    run_review "eus-review"   "enterprise_user_security_review.sql" || rc=$?
    ;;
esac

exit "$rc"
