#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Data Guard status report (role, mode, apply lag, gaps)
#
# dg_status.sh - Read-only Data Guard health snapshot for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. Fronts the in-DB report sql/dg_status.sql (run via
# the SQLcl saved connection dba_ai_conn / wallet) and, when dgmgrl is available,
# also prints the broker's read-only SHOW CONFIGURATION. NO changes are made.
#
# This is the automation layer the T3 Data Guard runbooks reference for "confirm
# current state" steps. It self-executes freely (T1, read-only).
#
# Subcommands:
#   db        (default) in-DB role/mode/lag/gap report via dba_ai_conn.
#   broker    dgmgrl SHOW CONFIGURATION + SHOW CONFIGURATION LAG (read-only).
#   all       both of the above.
#
# Secrets: wallet only. dgmgrl connects with "/" (OS auth) by default; override the
# connect identifier with ODB_DGMGRL_CONNECT but NEVER put a password on argv.
# 19c & 23ai: identical.
#
# Usage:
#   dg_status.sh [db|broker|all]

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

TIER="T1"
SUBCMD="${1:-db}"

ODB_DGMGRL_BIN="${ODB_DGMGRL_BIN:-dgmgrl}"
# Default to OS authentication ("/"). Operators may set a wallet-backed connect
# alias; a plaintext password is refused below.
ODB_DGMGRL_CONNECT="${ODB_DGMGRL_CONNECT:-/}"

print_banner "$TIER" "OBSERVE" "Data Guard status report (read-only)"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

case "$SUBCMD" in
  db|broker|all) : ;;
  -h|--help) usage; exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected db|broker|all)." >&2; usage; exit "$EX_USAGE" ;;
esac

report_db() {
  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "dg-status" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
    return "$EX_CONNECT"
  fi
  if ! connect_db "$SKILL" "dg-status" "@$SQL_DIR/dg_status.sql"; then
    return "$EX_CONNECT"
  fi
  log_event "$SKILL" "dg-status" "$TIER" false ok view=db -- "in-DB Data Guard status reported"
  return "$EX_OK"
}

report_broker() {
  # Refuse a plaintext password in the connect identifier.
  case "$ODB_DGMGRL_CONNECT" in
    */*@*|*password=*|*PASSWORD=*)
      log_event "$SKILL" "dg-status" "$TIER" false fail code="$EX_SECRET" -- "plaintext dgmgrl credential refused; use OS auth or a wallet alias"
      return "$EX_SECRET" ;;
  esac
  if ! command -v "$ODB_DGMGRL_BIN" >/dev/null 2>&1; then
    echo "[info] dgmgrl not found on PATH; skipping broker view (broker may not be in use)." >&2
    log_event "$SKILL" "dg-status" "$TIER" false noop view=broker -- "dgmgrl not present; broker view skipped"
    return "$EX_OK"
  fi
  local rc=0
  set +e
  printf 'SHOW CONFIGURATION;\nSHOW CONFIGURATION LAG;\n' \
    | "$ODB_DGMGRL_BIN" -silent "$ODB_DGMGRL_CONNECT" 2>&1 | _odb_redact
  rc=${PIPESTATUS[1]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "dg-status" "$TIER" false fail code="$EX_GENERAL" view=broker -- "dgmgrl SHOW CONFIGURATION returned $rc"
    return "$EX_GENERAL"
  fi
  log_event "$SKILL" "dg-status" "$TIER" false ok view=broker -- "broker configuration reported"
  return "$EX_OK"
}

rc=0
case "$SUBCMD" in
  db)     report_db || rc=$? ;;
  broker) report_broker || rc=$? ;;
  all)    report_db || rc=$?; report_broker || rc=$? ;;
esac
exit "$rc"
