#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only TDE keystore / wallet / encryption-posture report
#
# Encryption status check (supports the L3 TDE/wallet/key-rotation tasks). Runs
# sql/encryption_status.sql through the SQLcl saved connection dba_ai_conn
# (wallet-backed). Reports keystore state, master keys, encrypted tablespaces/columns.
# Reads metadata only — NEVER key material, NEVER a keystore password. Read-only.
#
# This is the safe, self-executing companion to the TDE runbooks: run it before and
# after any keystore/key operation to confirm posture. The mutating TDE operations
# themselves (open/close keystore, SET/rotate master key, encrypt tablespace) are
# TIER 3 and live in references/runbooks.md (#tde-setup, #wallet-mgmt, #key-rotation).
#
# Runs on Oracle 19c and 23ai EE. Idempotent (read-only).
#
# Usage:  encryption_status_check.sh [--help]
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="security"
TASK="encryption-status-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/encryption_status.sql"

case "${1:-}" in
  --help|-h)
    cat >&2 <<EOF
Usage: $(basename "$0")
Read-only (T1) TDE/wallet/encryption posture report. Uses SQLcl saved connection
dba_ai_conn; reads metadata only (no key material, no keystore password).
EOF
    exit "$EX_OK" ;;
  "") : ;;
  *) echo "ERROR: unknown argument: $1" >&2; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" OBSERVE "read-only TDE/wallet posture report (no key material read)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "reporting TDE/wallet posture (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "encryption status query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

_kv() { printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $1=\\([^ ]*\\).*/\\1/p" | tail -1; }
wallet_status="$(_kv wallet_status)"
wallet_open="$(_kv wallet_open)"
master_keys="$(_kv master_keys)"
enc_ts="$(_kv encrypted_tablespaces)"
enc_col="$(_kv encrypted_columns)"

[ -n "${master_keys:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false master_keys "$master_keys"
[ -n "${enc_ts:-}" ]      && emit_metric "$SKILL" "$TASK" "$TIER" false encrypted_tablespaces "$enc_ts"
[ -n "${enc_col:-}" ]     && emit_metric "$SKILL" "$TASK" "$TIER" false encrypted_columns "$enc_col"

# Finding: a keystore exists but is not OPEN -> encrypted data is inaccessible / at risk.
if [ "${wallet_status:-NONE}" != "NONE" ] && [ "${wallet_open:-NO}" != "YES" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=keystore_not_open wallet_status="${wallet_status}" -- "TDE keystore present but not OPEN — open it (runbook #wallet-mgmt) before accessing encrypted data"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok wallet_status="${wallet_status:-NONE}" wallet_open="${wallet_open:-NO}" -- "encryption posture report complete"
exit "$EX_OK"
