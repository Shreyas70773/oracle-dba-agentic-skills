#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only security baseline / CIS hardening assessment (self-executes freely)
#
# Security baseline / CIS hardening — ASSESSMENT half (L2). Runs
# sql/security_baseline_check.sql through the SQLcl saved connection dba_ai_conn
# (wallet-backed) and scores CIS-aligned controls (ctl_*=PASS|FAIL). Read-only:
# it never changes a parameter or revokes a grant. Applying fixes is the separate
# T2 wrapper scripts/harden_baseline.{sh,ps1} (dry-run default); structural / Vault
# controls are runbook-only (references/runbooks.md).
#
# Runs on Oracle 19c and 23ai EE. Idempotent (read-only).
#
# Usage:  security_baseline_check.sh [--max-fail N] [--help]
#   --max-fail N  exit non-zero scoring failure if FAILED controls exceed N (default: never fail).
#                 By default the script always exits 0 (surfaces findings); set --max-fail
#                 to make a scheduled job hard-fail when posture regresses.
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect, 1 (only if --max-fail exceeded).

set -euo pipefail

SKILL="security"
TASK="baseline-check-l2"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/security_baseline_check.sql"

MAX_FAIL=""   # empty = never hard-fail (pure surface)

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--max-fail N]
  --max-fail N  Exit 1 if more than N CIS controls FAIL (default: never hard-fail).
  --help        Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --max-fail) MAX_FAIL="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only CIS baseline assessment (scores only; never changes settings)"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "scoring CIS baseline (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "baseline query failed"
  exit "$rc"
fi

printf '%s\n' "$REPORT"

# Score every KEYVAL ctl_*=PASS|FAIL line.
pass=0; fail=0
while IFS= read -r ctl_line; do
  name="$(printf '%s' "$ctl_line" | sed -n 's/.*KEYVAL \(ctl_[A-Za-z0-9_]*\)=.*/\1/p')"
  verdict="$(printf '%s' "$ctl_line" | sed -n 's/.*KEYVAL ctl_[A-Za-z0-9_]*=\([A-Z]*\).*/\1/p')"
  [ -z "$name" ] && continue
  case "$verdict" in
    PASS) pass=$((pass + 1)) ;;
    FAIL) fail=$((fail + 1))
          log_event "$SKILL" "$TASK" "$TIER" false ok finding=baseline_fail control="$name" -- "CIS control FAILED — remediate via harden_baseline (T2) or runbook" ;;
  esac
done <<EOF
$(printf '%s\n' "$REPORT" | grep -E 'KEYVAL ctl_[A-Za-z0-9_]*=(PASS|FAIL)')
EOF

emit_metric "$SKILL" "$TASK" "$TIER" false baseline_controls_pass "$pass"
emit_metric "$SKILL" "$TASK" "$TIER" false baseline_controls_fail "$fail"

log_event "$SKILL" "$TASK" "$TIER" false ok controls_pass="$pass" controls_fail="$fail" -- "CIS baseline assessment complete"

if [ -n "$MAX_FAIL" ] && [ "$fail" -gt "$MAX_FAIL" ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" controls_fail="$fail" threshold="$MAX_FAIL" -- "FAILED controls exceed --max-fail threshold"
  exit "$EX_GENERAL"
fi

exit "$EX_OK"
