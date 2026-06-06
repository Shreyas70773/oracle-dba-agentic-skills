#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only secure-destruction readiness + evidence snapshot
#
# Secure data destruction readiness (L3 task; the read-only ASSESSMENT half is T1
# here, the actual DESTRUCTION - crypto-erase / OS wipe / media shred - is T3 ->
# references/runbooks.md#secure-destruction). For Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does:
#   * Runs sql/destruction_readiness.sql through the SQLcl saved connection
#     dba_ai_conn (wallet): TDE keystore status, encrypted vs unencrypted
#     tablespaces (crypto-erase viability), datafile paths to wipe. NEVER prints
#     key material and NEVER destroys anything.
#   * Pure read-only: no DML/DDL, no --execute. Emits KEYVAL + a metric.
#
# Usage:
#   checks/destruction_readiness.sh [--help]
#
# Exit codes: 0 ok, 4 connect.

set -euo pipefail

SKILL="decommission"
TASK="destruction-readiness"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "read-only secure-destruction readiness ; destroys nothing"

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  -h|--help) usage; exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
esac

set +e
OUT="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/destruction_readiness.sql")"
RC=$?
set -e
printf '%s\n' "$OUT"

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "destruction readiness report failed (rc=$RC)"
  exit "$EX_CONNECT"
fi

CE="$(printf '%s\n' "$OUT" | sed -n 's/^KEYVAL crypto_erase_viable=\([A-Za-z]\{1,\}\).*/\1/p' | tail -1)"
[ -n "$CE" ] && emit_metric "$SKILL" "$TASK" "$TIER" false crypto_erase_viable "$CE"

log_event "$SKILL" "$TASK" "$TIER" false ok crypto_erase_viable="${CE:-UNKNOWN}" -- "secure-destruction readiness assessed"
exit "$EX_OK"
