#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run ZDM EVAL only
#
# Zero Downtime Migration (ZDM) to cloud — EVALUATION / precheck driver for Oracle
# 19c & 23ai, EE, single_instance / Data Guard, on-prem source.
#
# What it does (REVERSIBLE — evaluation only):
#   * Wraps `zdmcli migrate database ... -eval`, ZDM's built-in NON-DESTRUCTIVE
#     evaluation mode. -eval validates connectivity, prerequisites, transport method,
#     and the full migration plan WITHOUT moving any data or cutting over.
#   * --dry-run (DEFAULT): prints the exact zdmcli command it WOULD run; changes nothing.
#   * --execute: runs the zdmcli EVAL job (still non-destructive — no cutover, no data move).
#
# This is the L2 automation the T3 ZDM CUTOVER runbook depends on. Launching the REAL
# migration (`zdmcli migrate database` WITHOUT -eval) performs the switchover/cutover to
# cloud and is DESTRUCTIVE/HA — it NEVER runs here; see references/runbooks.md#zdm-cutover.
# This script REFUSES to launch a non-eval migration job.
#
# Idempotent: querying an existing eval job by id is a no-op; re-running -eval is safe
# (ZDM eval creates a fresh evaluation job and does not mutate source/target).
#
# Credentials: ZDM uses SSH key auth to source/target hosts and wallet/SEPS for DB
# auth. This script never takes a DB password; --zdm-args is scanned for plaintext creds.
#
# Usage:
#   zdm_precheck.sh --zdm-home /u01/app/zdm --rsp /home/zdmuser/db_phys.rsp \
#       --source-node srcdb01 --target-node tgtdb01 --zdm-args "-sourcedb ORCL -ignore PATCH_CHECK"
#   zdm_precheck.sh --zdm-home /u01/app/zdm --query-job 42        # check an eval job
#
# Options:
#   --zdm-home PATH       ZDM software home (contains bin/zdmcli) (required unless on PATH)
#   --rsp PATH            ZDM response file describing the migration (required for eval)
#   --source-node NAME    source DB node name as registered with ZDM (required for eval)
#   --target-node NAME    target (cloud) DB node name (required for eval)
#   --zdm-args "..."      extra zdmcli args (NO credentials) appended verbatim
#   --query-job ID        instead of eval, query the status of an existing ZDM job id
#   --execute             actually run the zdmcli EVAL (otherwise preview only)
#   --dry-run             force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 5 dryrun-guard,
#   7 postcheck, 8 secret). 1 general for zdmcli failures.

set -euo pipefail

SKILL="cloning"
TASK="zdm-eval"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "ZDM evaluation/precheck ; --dry-run default ; --execute runs -eval ONLY"

usage() { sed -n '2,52p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

ZDM_HOME=""
RSP=""
SOURCE_NODE=""
TARGET_NODE=""
ZDM_ARGS=""
QUERY_JOB=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --zdm-home)    ZDM_HOME="${2:?}"; shift 2 ;;
    --rsp)         RSP="${2:?}"; shift 2 ;;
    --source-node) SOURCE_NODE="${2:?}"; shift 2 ;;
    --target-node) TARGET_NODE="${2:?}"; shift 2 ;;
    --zdm-args)    ZDM_ARGS="${2:?}"; shift 2 ;;
    --query-job)   QUERY_JOB="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run
    -h|--help)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# Locate zdmcli.
ZDMCLI="zdmcli"
if [ -n "$ZDM_HOME" ]; then ZDMCLI="$ZDM_HOME/bin/zdmcli"; fi

# Guard: never accept plaintext credentials in passthrough args.
case "$ZDM_ARGS" in
  */*@*|*password=*|*PASSWORD=*|*-rsp*password*)
    echo "ERROR: --zdm-args appears to contain plaintext credentials; refused. Use wallet/SEPS + SSH keys." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in zdm-args"
    exit "$EX_SECRET" ;;
esac

# Hard refusal: this driver only ever runs EVAL. If the operator tries to sneak a real
# migration verb in via --zdm-args, refuse — the real cutover belongs in the runbook.
case " $ZDM_ARGS " in
  *" -eval "*) : ;;  # explicit eval is fine
  *" migrate "*|*" -migrate "*)
    echo "ERROR: refusing to launch a real ZDM migration from this T2 driver. Use the cutover runbook." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" blocked code="$EX_APPROVAL" -- "refused non-eval migration; see runbooks.md#zdm-cutover"
    exit "$EX_APPROVAL" ;;
esac

# ---- query-job path (pure observe) ----------------------------------------------
if [ -n "$QUERY_JOB" ]; then
  QUERY_CMD="$ZDMCLI query job -jobid $QUERY_JOB"
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] WOULD run -----" >&2
    echo "$QUERY_CMD" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop job="$QUERY_JOB" -- "dry-run: query job preview"
    exit "$EX_OK"
  fi
  if ! command -v "${ZDMCLI%% *}" >/dev/null 2>&1 && [ ! -x "$ZDMCLI" ]; then
    echo "ERROR: zdmcli not found at '$ZDMCLI'." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "zdmcli not found"
    exit "$EX_GENERAL"
  fi
  set +e
  OUT="$($ZDMCLI query job -jobid "$QUERY_JOB" 2>&1)"; RC=$?
  set -e
  printf '%s\n' "$OUT" | _odb_redact >&2
  log_event "$SKILL" "$TASK" "$TIER" false ok job="$QUERY_JOB" rc="$RC" -- "queried ZDM job"
  exit "$EX_OK"
fi

# ---- eval path ------------------------------------------------------------------
if [ -z "$RSP" ] || [ -z "$SOURCE_NODE" ] || [ -z "$TARGET_NODE" ]; then
  echo "ERROR: --rsp, --source-node and --target-node are required for eval." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing eval args"
  exit "$EX_USAGE"
fi

# Build the EVAL command. -eval is the non-destructive evaluation flag.
EVAL_CMD="$ZDMCLI migrate database -rsp $RSP -sourcenode $SOURCE_NODE -targetnode $TARGET_NODE -eval"
[ -n "$ZDM_ARGS" ] && EVAL_CMD="$EVAL_CMD $ZDM_ARGS"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] ZDM EVALUATION command that WOULD run (non-destructive) -----" >&2
  echo "$EVAL_CMD" >&2
  echo "NOTE: real cutover (no -eval) is TIER-3; see references/runbooks.md#zdm-cutover" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop rsp="$RSP" src="$SOURCE_NODE" tgt="$TARGET_NODE" -- "dry-run: ZDM eval preview"
  exit "$EX_OK"
fi

# Precheck: response file exists & readable.
if ! precheck "$SKILL" "$TASK" "$TIER" "ZDM response file readable" -- test -r "$RSP"; then
  exit "$EX_PRECHECK"
fi
if ! command -v "${ZDMCLI%% *}" >/dev/null 2>&1 && [ ! -x "$ZDMCLI" ]; then
  echo "ERROR: zdmcli not found at '$ZDMCLI'." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "zdmcli not found"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok rsp="$RSP" src="$SOURCE_NODE" tgt="$TARGET_NODE" -- "starting ZDM eval"
set +e
OUT="$($ZDMCLI migrate database -rsp "$RSP" -sourcenode "$SOURCE_NODE" -targetnode "$TARGET_NODE" -eval $ZDM_ARGS 2>&1)"
RC=$?
set -e
printf '%s\n' "$OUT" | _odb_redact >&2

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$RC" -- "ZDM eval failed"
  exit "$EX_GENERAL"
fi

# Postcheck: eval output should not report FAIL/ERROR phases.
zdm_eval_clean() { printf '%s' "$OUT" | grep -Eqi 'FAIL|ERROR' && return 1 || return 0; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "ZDM eval reported no FAIL/ERROR" -- zdm_eval_clean; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false zdm_eval_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok rsp="$RSP" -- "ZDM eval completed cleanly; proceed to cutover runbook with approval"
exit "$EX_OK"
