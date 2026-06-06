#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only periodic access review / recertification report
#
# Produces the recertification evidence pack for Oracle 19c & 23ai, EE,
# single_instance / Data Guard: account inventory + status, dormant/never-logged-in
# accounts, privileged role membership, powerful ANY privileges, grantable object
# privileges, proxy relationships, and default-password accounts. Read-only; emits
# greppable KEYVAL metrics for trend/alerting. In-DB work runs through SQLcl saved
# connection dba_ai_conn (wallet). On Data Guard run against the PRIMARY (LAST_LOGIN
# is primary-side). No DML/DDL — runs immediately (no --execute).
#
# Usage:
#   access_review.sh [--dormant-days 90]
#
# Options:
#   --dormant-days N   idle/never-logged-in threshold in days (default 90)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="access-review"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "periodic access review / recertification (read-only)"

usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }

DORMANT_DAYS="90"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dormant-days) DORMANT_DAYS="${2:?}"; shift 2 ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if ! printf '%s' "$DORMANT_DAYS" | grep -Eq '^[0-9]+$'; then
  echo "ERROR: --dormant-days must be a non-negative integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "bad --dormant-days"
  exit "$EX_USAGE"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE DORMANT_DAYS=$DORMANT_DAYS
@$SQL_DIR/access_review.sql"; then
  exit "$EX_CONNECT"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok dormant_days="$DORMANT_DAYS" -- "access review / recertification pack produced"
exit "$EX_OK"
