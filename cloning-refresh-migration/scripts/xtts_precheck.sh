#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only XTTS / endian readiness driver (no changes)
#
# Cross-platform Transportable Tablespace (XTTS) + endian conversion READINESS driver
# for Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
#
# What it does (READ-ONLY):
#   * Runs sql/xtts_transport_check.sql for the requested tablespace set:
#       - endianness of source vs target platforms
#       - DBMS_TTS.TRANSPORT_SET_CHECK self-containment (TRANSPORT_SET_VIOLATIONS)
#       - tablespace existence/state
#   * Runs sql/endian_platform_check.sql to print the explicit convert-or-not decision
#     against a named target platform.
#   * Emits a clear PASS/FAIL summary an operator uses BEFORE running the TIER-3
#     XTTS transport runbook (references/runbooks.md#xtts and #endian-convert).
#
# This is the L1 automation the T3 XTTS / endian-conversion runbooks depend on. The
# actual SET TABLESPACE READ ONLY, RMAN CONVERT, datafile copy, and IMPDP
# TRANSPORT_DATAFILES plug-in are DESTRUCTIVE/structural and live in the runbook — NOT here.
#
# Read-only: makes NO changes, so there is no --execute / dry-run gate (T1).
#
# Credentials: in-DB checks run through the SQLcl saved wallet connection dba_ai_conn.
#
# Usage:
#   xtts_precheck.sh --tablespaces USERS,SALES_DATA --target-platform "Linux x86 64-bit"
#   xtts_precheck.sh --tablespaces USERS
#
# Options:
#   --tablespaces CSV         tablespace set to transport (required)
#   --target-platform NAME    exact platform_name of the destination (optional but
#                             recommended; drives the convert decision)
#   --no-constraints          pass incl_constraints=FALSE to TRANSPORT_SET_CHECK
#   -h | --help
#
# Exit codes: 0 ok (readiness PASS), 2 usage, 3 precheck (NOT transportable), 4 connect.

set -euo pipefail

SKILL="cloning"
TASK="xtts-precheck"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "OBSERVE" "XTTS / endian readiness ; read-only"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

TABLESPACES=""
TARGET_PLATFORM=""
INCL_CONSTRAINTS="TRUE"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tablespaces)     TABLESPACES="${2:?}"; shift 2 ;;
    --target-platform) TARGET_PLATFORM="${2:?}"; shift 2 ;;
    --no-constraints)  INCL_CONSTRAINTS="FALSE"; shift ;;
    -h|--help)         usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$TABLESPACES" ]; then
  echo "ERROR: --tablespaces CSV is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "missing --tablespaces"
  exit "$EX_USAGE"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok ts="$TABLESPACES" target="${TARGET_PLATFORM:-unspecified}" -- "starting XTTS/endian readiness"

# 1. Transport-set self-containment + endianness (hard gate inside the SQL: exit 3).
xtts_chk() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE XTTS_TS=$TABLESPACES
DEFINE XTTS_INCL_CONSTRAINTS=$INCL_CONSTRAINTS
@$SQL_DIR/xtts_transport_check.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "transport set $TABLESPACES self-contained" -- xtts_chk; then
  echo "RESULT: FAIL — transport set not ready (see violations above)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" ts="$TABLESPACES" -- "XTTS readiness FAILED"
  exit "$EX_PRECHECK"
fi

# 2. Endian / convert decision (informational; failure here is only a connect issue).
if [ -n "$TARGET_PLATFORM" ]; then
  connect_db "$SKILL" "$TASK" \
    "DEFINE TGT_PLATFORM=$TARGET_PLATFORM
@$SQL_DIR/endian_platform_check.sql" || {
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "endian check connect failed"
      exit "$EX_CONNECT"
    }
fi

echo "RESULT: PASS — transport set is self-contained. Review the endian decision above," >&2
echo "        then follow references/runbooks.md#xtts (and #endian-convert if endians differ)." >&2
emit_metric "$SKILL" "$TASK" "$TIER" false xtts_ready 1
log_event "$SKILL" "$TASK" "$TIER" false ok ts="$TABLESPACES" -- "XTTS readiness PASSED"
exit "$EX_OK"
