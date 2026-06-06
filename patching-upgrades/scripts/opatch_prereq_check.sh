#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run the checks
#
# opatch_prereq_check.sh - OPatch prerequisite & conflict analysis for an Oracle RU
# (or one-off) patch BEFORE any apply. This is the automation that the RU / GI / OJVM
# runbooks depend on. It NEVER applies a patch (apply/rollback are TIER 3 runbooks).
# It runs only the read/analyze OPatch verbs:
#   - opatch lsinventory            (current inventory snapshot)
#   - opatch version / checkActive  (env sanity)
#   - opatch prereq CheckConflictAgainstOHWithDetail  (does the patch conflict?)
#   - opatch prereq CheckSystemSpace / CheckPatchApplicableOnCurrentPlatform
#   - opatch util checkInstallStatus / lsinventory -detail  (where useful)
# and emits a clear GO / NO-GO verdict. Mechanism: script (OS/host; OPatch binary
# cannot go through SQLcl MCP). Will later front the guarded "oracle-dba-ops" MCP.
#
# Why TIER 2 (not T1): although these verbs are analysis-only, OPatch touches the
# inventory lock and writes logs under the OPatch tree, so we treat it as a gated,
# previewable, fully-logged action with a postcheck — consistent with the contract.
#
#   --dry-run (DEFAULT) print the exact OPatch commands that WOULD run; touch nothing.
#   --execute           actually run the analyze/prereq verbs and produce the verdict.
#
# Idempotent: read-only analysis; re-running yields the same verdict and changes no
# patch state. Safe to run any number of times in a window.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_ORACLE_HOME   target ORACLE_HOME to analyze       (default $ORACLE_HOME)
#   ODB_PATCH_DIR     unzipped patch top dir (the dir that CONTAINS the patch id
#                     subdir, i.e. where you'd run `opatch prereq ... -ph .`)
#   ODB_PATCH_ID      patch id (RU bundle id) for reporting / targeted checks
#   ODB_OPATCH_BIN    path to opatch                       (default $OH/OPatch/opatch)
#   ODB_MIN_SPACE_MB  minimum free MB required in OH       (default 10240)
#
# Secrets: none needed (OPatch analysis is local/OS auth). No plaintext anywhere.
# 19c & 23ai: OPatch verbs identical; OPatch VERSION differs (23ai ships a newer
# OPatch). See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="patching"
TASK="opatch-prereq"
TIER="T2"

ORACLE_HOME_T="${ODB_ORACLE_HOME:-${ORACLE_HOME:-}}"
PATCH_DIR="${ODB_PATCH_DIR:-}"
PATCH_ID="${ODB_PATCH_ID:-}"
MIN_SPACE_MB="${ODB_MIN_SPACE_MB:-10240}"
OPATCH_BIN="${ODB_OPATCH_BIN:-}"

print_banner "$TIER" "REVERSIBLE" "OPatch prereq/conflict analysis (no apply) ; --dry-run default, --execute to run"

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
}
for a in "$@"; do case "$a" in -h|--help) usage; exit "$EX_OK";; esac; done

require_dry_run "$@"

# ---- resolve & validate environment ----------------------------------------
if [ -z "$ORACLE_HOME_T" ]; then
  echo "ERROR: ORACLE_HOME not set (export ORACLE_HOME or ODB_ORACLE_HOME)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "ORACLE_HOME unset"
  exit "$EX_USAGE"
fi
[ -z "$OPATCH_BIN" ] && OPATCH_BIN="$ORACLE_HOME_T/OPatch/opatch"

# Guard: refuse any credential-looking input (defensive; OPatch needs none).
if ! _odb_assert_no_plaintext_secret "$ORACLE_HOME_T" "$PATCH_DIR" "$PATCH_ID"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

# The list of analyze/prereq commands we intend to run, in order.
build_cmd_plan() {
  printf '%s\n' \
    "\"$OPATCH_BIN\" version -oh \"$ORACLE_HOME_T\"" \
    "\"$OPATCH_BIN\" lsinventory -oh \"$ORACLE_HOME_T\""
  if [ -n "$PATCH_DIR" ]; then
    printf '%s\n' \
      "\"$OPATCH_BIN\" prereq CheckConflictAgainstOHWithDetail -ph \"$PATCH_DIR\" -oh \"$ORACLE_HOME_T\"" \
      "\"$OPATCH_BIN\" prereq CheckPatchApplicableOnCurrentPlatform -ph \"$PATCH_DIR\"" \
      "\"$OPATCH_BIN\" prereq CheckSystemSpace -ph \"$PATCH_DIR\""
  fi
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] ORACLE_HOME=$ORACLE_HOME_T  PATCH_DIR=${PATCH_DIR:-<none>}  PATCH_ID=${PATCH_ID:-<none>}" >&2
  echo "[dry-run] The following OPatch analyze/prereq commands WOULD run (no apply, ever):" >&2
  build_cmd_plan | sed 's/^/    /' >&2
  echo "[dry-run] A GO/NO-GO verdict is produced only on --execute." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop home="$ORACLE_HOME_T" patch="${PATCH_ID:-none}" -- "dry-run: printed OPatch prereq plan; ran nothing"
  exit "$EX_OK"
fi

# ---- execute: precheck the environment first --------------------------------
env_precheck() { [ -x "$OPATCH_BIN" ] && [ -d "$ORACLE_HOME_T" ]; }
if ! precheck "$SKILL" "$TASK" "$TIER" "opatch present + ORACLE_HOME exists" -- env_precheck; then
  echo "ERROR: opatch not executable at '$OPATCH_BIN' or ORACLE_HOME missing." >&2
  exit "$EX_PRECHECK"
fi

run_opatch() {
  # run_opatch <label> <args...> ; returns opatch rc, echoes redacted output
  local label="$1"; shift
  echo "----- opatch $label -----" >&2
  local out rc
  set +e
  out="$("$OPATCH_BIN" "$@" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

VERDICT="GO"
CONFLICTS="unknown"
SPACE_OK="unknown"

# 1) version + active inventory (sanity)
run_opatch "version" version -oh "$ORACLE_HOME_T" || true
if ! run_opatch "lsinventory" lsinventory -oh "$ORACLE_HOME_T"; then
  VERDICT="NO-GO"
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "lsinventory failed (inventory may be corrupt/locked)"
fi

# 2) conflict + applicability + space (only if a patch dir was provided)
if [ -n "$PATCH_DIR" ]; then
  if [ ! -d "$PATCH_DIR" ]; then
    echo "ERROR: ODB_PATCH_DIR '$PATCH_DIR' does not exist." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "patch dir missing"
    exit "$EX_USAGE"
  fi

  set +e
  conflict_out="$("$OPATCH_BIN" prereq CheckConflictAgainstOHWithDetail -ph "$PATCH_DIR" -oh "$ORACLE_HOME_T" 2>&1)"
  conflict_rc=$?
  set -e
  printf '%s\n' "$conflict_out" | _odb_redact
  if [ "$conflict_rc" -eq 0 ] && printf '%s' "$conflict_out" | grep -qi 'Prereq "checkConflictAgainstOHWithDetail" passed'; then
    CONFLICTS="none"
  else
    CONFLICTS="present"
    VERDICT="NO-GO"
  fi

  run_opatch "CheckPatchApplicableOnCurrentPlatform" prereq CheckPatchApplicableOnCurrentPlatform -ph "$PATCH_DIR" \
    || VERDICT="NO-GO"

  set +e
  space_out="$("$OPATCH_BIN" prereq CheckSystemSpace -ph "$PATCH_DIR" 2>&1)"
  space_rc=$?
  set -e
  printf '%s\n' "$space_out" | _odb_redact
  if [ "$space_rc" -eq 0 ] && printf '%s' "$space_out" | grep -qi 'passed'; then
    SPACE_OK="yes"
  else
    SPACE_OK="no"
    VERDICT="NO-GO"
  fi
else
  echo "[note] ODB_PATCH_DIR not set: ran inventory/version only (no conflict/space prereq)." >&2
fi

# 3) raw free-space cross-check on the ORACLE_HOME filesystem
home_free_mb="$(df -Pm "$ORACLE_HOME_T" 2>/dev/null | awk 'NR==2{print $4}')"
if [ -n "$home_free_mb" ] && [ "$home_free_mb" -lt "$MIN_SPACE_MB" ]; then
  echo "WARN: ORACLE_HOME free space ${home_free_mb}MB < required ${MIN_SPACE_MB}MB." >&2
  VERDICT="NO-GO"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false oh_free_mb "${home_free_mb:-unknown}"
log_event "$SKILL" "$TASK" "$TIER" false ok home="$ORACLE_HOME_T" patch="${PATCH_ID:-none}" conflicts="$CONFLICTS" space_ok="$SPACE_OK" verdict="$VERDICT" -- "OPatch prereq analysis complete"

echo "================================================================" >&2
echo " OPatch prereq VERDICT: $VERDICT  (conflicts=$CONFLICTS space=$SPACE_OK)" >&2
echo " GO  => proceed to the apply RUNBOOK (references/runbooks.md#ru-apply)" >&2
echo " NO-GO => resolve conflicts/space; do NOT apply. See runbook pre-flight." >&2
echo "================================================================" >&2

# Postcheck: a NO-GO is a legitimate, non-error outcome (we successfully determined
# the system is not ready). We only fail the script if the analysis itself broke.
verdict_known() { [ "$VERDICT" = "GO" ] || [ "$VERDICT" = "NO-GO" ]; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "prereq verdict produced" -- verdict_known; then
  exit "$EX_POSTCHECK"
fi

# Surface NO-GO via a distinct, documented exit so schedulers/orchestrators can gate.
if [ "$VERDICT" = "NO-GO" ]; then
  exit "$EX_PRECHECK"   # 3: "not ready / do not proceed to apply"
fi
exit "$EX_OK"
