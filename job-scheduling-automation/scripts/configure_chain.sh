#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; configure=T2 (--dry-run default ; --execute to act)
#
# Job chain configuration (L2). Builds a canonical 2-step linear DBMS_SCHEDULER
# chain (STEP1 -> on SUCCEEDED -> STEP2 -> END, fail on any ERROR) via the SQLcl
# saved connection dba_ai_conn (wallet). In-DB SQL routes through
# sql/configure_chain.sql (create) and sql/chain_status.sql (inspect). Arbitrary
# DAGs are an operator task documented in references/runbooks.md#chain-build.
#
# Subcommands:
#   status   [--owner O --name C]            (T1, OBSERVE) inventory chains/steps/rules. Read-only.
#   configure --owner O --name C \
#             --step1 S1 --step1-prog P1 \
#             --step2 S2 --step2-prog P2     (T2, REVERSIBLE) create the chain. --dry-run default.
#
# Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
# IDEMPOTENT: existing chain -> no-op (state=exists); never drops a chain
# (drop is the T3 runbook #chain-drop). Step PROGRAMS must already exist.
#
# Usage:
#   configure_chain.sh status
#   configure_chain.sh status --owner HR --name ETL_CHAIN
#   configure_chain.sh configure --owner HR --name ETL_CHAIN \
#       --step1 EXTRACT --step1-prog HR.PRG_EXTRACT \
#       --step2 LOAD    --step2-prog HR.PRG_LOAD [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="jobs"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|configure) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|configure)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
CHAIN_OWNER=""; CHAIN_NAME=""
STEP1_NAME=""; STEP1_PROG=""; STEP2_NAME=""; STEP2_PROG=""
COMMENTS="chain created by oracle-dba-job-scheduling-automation"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)      CHAIN_OWNER="${2:?value required}"; shift 2 ;;
    --name)       CHAIN_NAME="${2:?value required}"; shift 2 ;;
    --step1)      STEP1_NAME="${2:?value required}"; shift 2 ;;
    --step1-prog) STEP1_PROG="${2:?value required}"; shift 2 ;;
    --step2)      STEP2_NAME="${2:?value required}"; shift 2 ;;
    --step2-prog) STEP2_PROG="${2:?value required}"; shift 2 ;;
    --comments)   COMMENTS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

_valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
# Program refs may be SCHEMA.PROGRAM or PROGRAM.
_valid_prog() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}(\.[A-Za-z][A-Za-z0-9_$#]{0,127})?$'; }

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  TASK="chain-status-l1"
  print_banner "$TIER" OBSERVE "read-only job chain inventory"
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  # Scope to one chain if given, else fleet-wide ('%').
  OWN="${CHAIN_OWNER:-%}"; NAM="${CHAIN_NAME:-%}"
  if ! connect_db "$SKILL" "$TASK" "DEFINE CHAIN_OWNER=$OWN
DEFINE CHAIN_NAME=$NAM
@$SQL_DIR/chain_status.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "chain status reported"
  exit "$EX_OK"
fi

# ============================ CONFIGURE (T2) ===============================
TIER="T2"
TASK="configure-chain"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "create 2-step job chain ; --dry-run default ; --execute to act"

if [ -z "$CHAIN_OWNER" ] || [ -z "$CHAIN_NAME" ] || [ -z "$STEP1_NAME" ] || [ -z "$STEP1_PROG" ] || [ -z "$STEP2_NAME" ] || [ -z "$STEP2_PROG" ]; then
  echo "ERROR: configure requires --owner --name --step1 --step1-prog --step2 --step2-prog." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! _valid_ident "$CHAIN_OWNER" || ! _valid_ident "$CHAIN_NAME" || ! _valid_ident "$STEP1_NAME" || ! _valid_ident "$STEP2_NAME"; then
  echo "ERROR: --owner/--name/--step1/--step2 must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
if ! _valid_prog "$STEP1_PROG" || ! _valid_prog "$STEP2_PROG"; then
  echo "ERROR: --step1-prog/--step2-prog must be PROGRAM or SCHEMA.PROGRAM identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid program reference"
  exit "$EX_USAGE"
fi
case "$COMMENTS" in *$'\n'*) echo "ERROR: --comments must be single-line." >&2; exit "$EX_USAGE" ;; esac

FULL="$(printf '%s.%s' "$CHAIN_OWNER" "$CHAIN_NAME" | tr '[:lower:]' '[:upper:]')"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE_CHAIN $FULL -----" >&2
  echo "  step1: $STEP1_NAME -> program $STEP1_PROG" >&2
  echo "  step2: $STEP2_NAME -> program $STEP2_PROG" >&2
  echo "  rules: START step1 ; step1 SUCCEEDED -> step2 ; step2 SUCCEEDED -> END ; any ERROR -> END 1" >&2
  echo "(idempotent: if $FULL already exists, the action is a no-op; step programs must already exist)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop chain="$FULL" -- "dry-run preview; --execute to create chain"
  exit "$EX_OK"
fi

# Precheck: both step programs already exist (chains reference, never create, programs).
progs_exist() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_programs
     WHERE owner||'.'||program_name=UPPER('$STEP1_PROG') OR program_name=UPPER('$STEP1_PROG');
     SELECT COUNT(*) c FROM dba_scheduler_programs
     WHERE owner||'.'||program_name=UPPER('$STEP2_PROG') OR program_name=UPPER('$STEP2_PROG');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "step programs exist" -- progs_exist; then
  echo "ERROR: one or both step programs not found. Create the programs first." >&2
  exit "$EX_PRECHECK"
fi

run_create() {
  connect_db "$SKILL" "$TASK" "DEFINE CHAIN_OWNER=$CHAIN_OWNER
DEFINE CHAIN_NAME=$CHAIN_NAME
DEFINE STEP1_NAME=$STEP1_NAME
DEFINE STEP1_PROG=$STEP1_PROG
DEFINE STEP2_NAME=$STEP2_NAME
DEFINE STEP2_PROG=$STEP2_PROG
DEFINE COMMENTS=$COMMENTS
@$SQL_DIR/configure_chain.sql"
}

set +e
OUT="$(run_create)"; rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" chain="$FULL" -- "create chain failed"
  exit "$EX_GENERAL"
fi

chain_present() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_scheduler_chains WHERE owner=UPPER('$CHAIN_OWNER') AND chain_name=UPPER('$CHAIN_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "chain $FULL present" -- chain_present; then
  exit "$EX_POSTCHECK"
fi

if printf '%s\n' "$OUT" | grep -q 'chain_state=exists'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop chain="$FULL" -- "chain already existed; no change (idempotent)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok chain="$FULL" -- "job chain created+enabled. Rollback: DISABLE then DROP_CHAIN (see runbooks #chain-drop)"
fi
exit "$EX_OK"
