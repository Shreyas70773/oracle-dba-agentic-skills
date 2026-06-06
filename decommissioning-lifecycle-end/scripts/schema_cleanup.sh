#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Schema / object cleanup (L2) for Oracle 19c & 23ai, EE, single_instance /
# Data Guard, on-prem.
#
# What it does (REVERSIBLE quarantine, NOT a drop):
#   * For each named application schema, ACCOUNT LOCK + PASSWORD EXPIRE it so no
#     one can log in, WITHOUT dropping a single object. This is the standard,
#     reversible "park the schema" step before a database is retired: data is
#     untouched and can be unlocked (ALTER USER <u> ACCOUNT UNLOCK) at any time.
#   * Runs sql/schema_quarantine.sql (guarded: refuses oracle_maintained='Y'
#     dictionary accounts; no-op if already LOCKED) then verifies with
#     sql/schema_quarantine_verify.sql.
#   * Idempotent: an already-LOCKED schema -> noop. Re-runnable safely.
#   * Dry-run is DEFAULT: previews the exact ALTER USER per schema, changes nothing.
#
# WHY T2 (not T3): LOCK+EXPIRE is fully reversible and destroys no data. DROP USER
#   ... CASCADE (irreversible object removal) is deliberately NOT done here - it is
#   a T3 runbook action -> references/runbooks.md#schema-drop.
#
# Usage:
#   schema_cleanup.sh --schemas APPA,APPB [--execute]
#
# Options:
#   --schemas A,B,C    comma-separated application schema names (required)
#   --execute          actually LOCK+EXPIRE (otherwise dry-run preview only)
#   --dry-run          force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

set -euo pipefail

SKILL="decommission"
TASK="schema-cleanup"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "schema quarantine (lock+expire, no drop) ; --dry-run default ; --execute to act"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
SCHEMAS=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --schemas)  SCHEMAS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$SCHEMAS" ]; then
  echo "ERROR: --schemas A,B,C is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --schemas"
  exit "$EX_USAGE"
fi

# Secret guard on the schema list (no creds should ever appear here).
if ! _odb_assert_no_plaintext_secret "$SCHEMAS"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in --schemas"
  exit "$EX_SECRET"
fi

# Normalise the comma list into iterable tokens.
IFS=',' read -r -a SCHEMA_ARR <<< "$SCHEMAS"

overall_rc="$EX_OK"
for raw in "${SCHEMA_ARR[@]}"; do
  USR="$(printf '%s' "$raw" | tr -d ' ' | tr '[:lower:]' '[:upper:]')"
  [ -z "$USR" ] && continue

  if [ "$ODB_DRY_RUN" = true ]; then
    # Preview path: run the quarantine SQL with DO_EXECUTE=NO (prints intended ALTER).
    echo "----- [dry-run] schema '$USR' -----" >&2
    set +e
    connect_db "$SKILL" "$TASK" \
      "DEFINE QUARANTINE_USER=$USR
DEFINE DO_EXECUTE=NO
@$SQL_DIR/schema_quarantine.sql" >&2
    set -e
    log_event "$SKILL" "$TASK" "$TIER" true noop user="$USR" -- "dry-run preview; --execute to lock+expire"
    continue
  fi

  # EXECUTE path. Precheck: schema exists and is NOT oracle-maintained (the SQL
  # also re-guards this; precheck fails fast and clearly).
  sc_precheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT 1 FROM dba_users WHERE username='$USR' AND oracle_maintained='N';"
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "schema $USR exists and is application-owned" -- sc_precheck; then
    echo "WARN: skipping '$USR' (not found or Oracle-maintained)." >&2
    overall_rc="$EX_PRECHECK"
    continue
  fi

  set +e
  connect_db "$SKILL" "$TASK" \
    "DEFINE QUARANTINE_USER=$USR
DEFINE DO_EXECUTE=YES
@$SQL_DIR/schema_quarantine.sql"
  RC=$?
  set -e
  if [ "$RC" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" user="$USR" -- "quarantine SQL failed (rc=$RC)"
    overall_rc="$EX_GENERAL"
    continue
  fi

  # Postcheck: confirm the schema is now LOCKED.
  sc_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "DEFINE QUARANTINE_USER=$USR
@$SQL_DIR/schema_quarantine_verify.sql"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "schema $USR is LOCKED" -- sc_postcheck; then
    overall_rc="$EX_POSTCHECK"
    continue
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok user="$USR" -- "schema quarantined (locked+expired)"
done

if [ "$overall_rc" -eq "$EX_OK" ]; then
  emit_metric "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" schema_cleanup_rc 0
fi
exit "$overall_rc"
