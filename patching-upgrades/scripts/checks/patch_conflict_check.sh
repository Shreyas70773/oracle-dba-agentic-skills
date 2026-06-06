#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only opatch conflict/prereq analysis for a candidate patch ; self-executes freely
#
# patch_conflict_check.sh - L1 conflict DETECTION for a candidate patch BEFORE you apply
# it. Runs opatch's read-only prereq analyzers against an unzipped patch directory:
#   - CheckConflictAgainstOHWithDetail  (does the patch conflict with what's installed?)
#   - CheckSystemSpace                  (enough space in the home + inventory?)
#   - CheckApplicable / CheckRollbackable
# It ALSO records lsinventory so a human can see the current patch set. It does NOT apply,
# roll back, or modify anything - actual conflict RESOLUTION (rollback, merge/MLR request,
# napply) is TIER 3 and lives in references/runbooks.md#patch-conflict.
#
# opatch is a host tool (cannot go through SQLcl MCP) -> .sh/.ps1 mechanism. Read-only,
# idempotent (re-running the analyzers changes nothing).
#
# Usage:
#   patch_conflict_check.sh --oracle-home DIR --patch-dir DIR [--help]
#     --patch-dir   directory of the UNZIPPED patch (contains the <patch_id>/ folder or
#                   etc/config/inventory.xml). For a bundle, point at the top patch dir.
# Exit codes: 0 ok (analysis ran; conflicts are REPORTED as findings, not a script error),
#   2 usage, 3 precheck (opatch/patch dir missing), 1 if opatch itself errors.
# A detected conflict is a FINDING (logged, surfaced, non-zero "conflicts" metric) but the
# script still exits 0 - detection is the job; resolution is the T3 runbook.

set -euo pipefail

SKILL="patching"
TASK="patch-conflict-check-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

ORACLE_HOME_ARG="${ORACLE_HOME:-}"
PATCH_DIR=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --oracle-home DIR --patch-dir DIR
  --oracle-home DIR   ORACLE_HOME the patch would be applied to (default \$ORACLE_HOME).
  --patch-dir DIR     Directory of the UNZIPPED candidate patch.
  --help              Show this help.
Read-only (T1): runs opatch prereq analyzers only. Never applies/rolls back a patch.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --oracle-home) ORACLE_HOME_ARG="${2:?value required}"; shift 2 ;;
    --patch-dir)   PATCH_DIR="${2:?value required}"; shift 2 ;;
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only opatch conflict/prereq analysis"

if [ -z "$ORACLE_HOME_ARG" ] || [ ! -x "$ORACLE_HOME_ARG/OPatch/opatch" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" home="${ORACLE_HOME_ARG:-unset}" -- "opatch not found under ORACLE_HOME/OPatch"
  exit "$EX_PRECHECK"
fi
if [ -z "$PATCH_DIR" ] || [ ! -d "$PATCH_DIR" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" patch_dir="${PATCH_DIR:-unset}" -- "patch directory missing; unzip the patch first"
  exit "$EX_PRECHECK"
fi

OPATCH="$ORACLE_HOME_ARG/OPatch/opatch"
export ORACLE_HOME="$ORACLE_HOME_ARG"

log_event "$SKILL" "$TASK" "$TIER" false ok home="$ORACLE_HOME_ARG" patch_dir="$PATCH_DIR" -- "running read-only opatch prereq analyzers"

run_opatch() {  # $* = opatch args ; echoes redacted output, returns opatch rc
  local rc
  set +e
  "$OPATCH" "$@" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}

echo "=== opatch version ===" >&2
run_opatch version || true

echo "=== CheckConflictAgainstOHWithDetail (patch dir: $PATCH_DIR) ===" >&2
set +e
CONFLICT_OUT="$("$OPATCH" prereq CheckConflictAgainstOHWithDetail -phBaseDir "$PATCH_DIR" 2>&1 | _odb_redact)"
rc_conf=$?
set -e
printf '%s\n' "$CONFLICT_OUT"

echo "=== CheckSystemSpace ===" >&2
run_opatch prereq CheckSystemSpace -phBaseDir "$PATCH_DIR" || true

echo "=== CheckApplicable ===" >&2
run_opatch prereq CheckApplicable -phBaseDir "$PATCH_DIR" || true

echo "=== lsinventory (current home patch set) ===" >&2
run_opatch lsinventory || true

# Detect conflicts from the analyzer output. opatch prints "Prereq ... passed" on success
# and lists "Conflict" / "are not compatible" / "Prereq ... failed" on conflict.
conflicts=0
if printf '%s' "$CONFLICT_OUT" | grep -Eqi 'conflict|are not compatible|Prereq .* failed|patches .* conflict'; then
  conflicts=1
fi
# A clean run prints "Prereq ... passed".
passed=0
if printf '%s' "$CONFLICT_OUT" | grep -Eqi 'Prereq .* passed|passes'; then
  passed=1
fi

emit_metric "$SKILL" "$TASK" "$TIER" false patch_conflicts_detected "$conflicts"

if [ "$rc_conf" -ne 0 ] && [ "$conflicts" -eq 0 ]; then
  # opatch itself errored (not a clean conflict report)
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "opatch prereq analyzer returned $rc_conf (see output)"
  exit "$EX_GENERAL"
fi

if [ "$conflicts" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=patch_conflict patch_dir="$PATCH_DIR" -- "CONFLICT detected; DO NOT apply. Resolve via runbook #patch-conflict (rollback/merge/MLR/napply)"
  echo "" >&2
  echo "FINDING: patch conflict detected. Resolution is TIER 3 (human + approval token):" >&2
  echo "  references/runbooks.md#patch-conflict" >&2
elif [ "$passed" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=none -- "no conflicts; prereq checks passed (still apply via the patch runbook/OPatchAuto, never auto)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=indeterminate -- "analyzer output did not clearly pass/conflict; review output above manually"
fi

exit "$EX_OK"
