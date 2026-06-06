#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only heterogeneous-migration readiness (non-Oracle source/target)
#
# Heterogeneous migration READINESS driver (non-Oracle <-> Oracle) for Oracle 19c &
# 23ai, EE, single_instance / Data Guard, on-prem.
#
# What it does (READ-ONLY):
#   * In-DB: runs sql/heterogeneous_gateway_check.sql to confirm the Oracle Database
#     Gateway / Heterogeneous Services DB link to the non-Oracle DB exists and answers
#     a live probe (this backs SQL Developer / GoldenGate non-Oracle staging).
#   * OS-side: best-effort inspection of the gateway init file (initDG4*.ora /
#     init<sid>.ora) and the listener entry for the HS SID, so the operator can see
#     the wiring without changing it.
#   * Emits a PASS/FAIL summary used BEFORE the TIER-3 heterogeneous migration runbook
#     (references/runbooks.md#heterogeneous).
#
# This is the L1 automation the T3 heterogeneous-migration runbook depends on. The
# actual data movement, GoldenGate extract/replicat setup, schema conversion, and
# cutover are DESTRUCTIVE/structural and live in the runbook — NOT here.
#
# Read-only (T1): no --execute / dry-run gate.
#
# Credentials: in-DB checks run through the SQLcl saved wallet connection dba_ai_conn.
# The DB link's credential lives in the link/wallet, never on argv here.
#
# Usage:
#   heterogeneous_readiness.sh --dblink PGSRC
#   heterogeneous_readiness.sh --dblink MSSQL_FIN --gateway-init /u01/app/oracle/product/19c/dg4msql/admin/initDG4MSQL.ora
#
# Options:
#   --dblink NAME         DB link to the non-Oracle DB (required)
#   --gateway-init PATH   gateway init file to display (optional, read-only)
#   --tns-admin PATH      TNS_ADMIN dir whose listener.ora to inspect (optional)
#   -h | --help
#
# Exit codes: 0 ok (PASS), 2 usage, 3 precheck (gateway NOT ready), 4 connect.

set -euo pipefail

SKILL="cloning"
TASK="hetero-readiness"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "heterogeneous gateway readiness ; read-only"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

DBLINK=""
GATEWAY_INIT=""
TNS_ADMIN_DIR=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dblink)       DBLINK="${2:?}"; shift 2 ;;
    --gateway-init) GATEWAY_INIT="${2:?}"; shift 2 ;;
    --tns-admin)    TNS_ADMIN_DIR="${2:?}"; shift 2 ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$DBLINK" ]; then
  echo "ERROR: --dblink NAME is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "missing --dblink"
  exit "$EX_USAGE"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok dblink="$DBLINK" -- "starting heterogeneous gateway readiness"

# 1. OS-side: show gateway init file (redacted) — informational only.
if [ -n "$GATEWAY_INIT" ]; then
  if [ -r "$GATEWAY_INIT" ]; then
    echo "----- gateway init file: $GATEWAY_INIT -----" >&2
    _odb_redact < "$GATEWAY_INIT" >&2 || true
  else
    echo "WARN: gateway init file not readable: $GATEWAY_INIT" >&2
  fi
fi

# 2. OS-side: show listener entries referencing the HS program (dg4*) — informational.
if [ -n "$TNS_ADMIN_DIR" ] && [ -r "$TNS_ADMIN_DIR/listener.ora" ]; then
  echo "----- listener.ora HS/dg4 entries: $TNS_ADMIN_DIR/listener.ora -----" >&2
  grep -Ein 'dg4|hsodbc|PROGRAM|SID_NAME|GLOBAL_DBNAME' "$TNS_ADMIN_DIR/listener.ora" 2>/dev/null | _odb_redact >&2 || true
fi

# 3. In-DB: gateway DB link existence + live probe (hard gate: exit 3 if not ready).
hetero_chk() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE DBLINK=$DBLINK
@$SQL_DIR/heterogeneous_gateway_check.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "gateway link $DBLINK reachable" -- hetero_chk; then
  echo "RESULT: FAIL — gateway link '$DBLINK' missing or probe failed (see above)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" dblink="$DBLINK" -- "heterogeneous readiness FAILED"
  exit "$EX_PRECHECK"
fi

echo "RESULT: PASS — gateway link '$DBLINK' answered the probe." >&2
echo "        Proceed with references/runbooks.md#heterogeneous for the migration plan." >&2
emit_metric "$SKILL" "$TASK" "$TIER" false hetero_ready 1
log_event "$SKILL" "$TASK" "$TIER" false ok dblink="$DBLINK" -- "heterogeneous readiness PASSED"
exit "$EX_OK"
