#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to run patchmgr PRECHECK
#
# patch_precheck.sh - Run the Exadata patch READINESS PRECHECK for storage cells,
# RoCE/InfiniBand switches, or compute (db) nodes. This wrapper ONLY runs the
# non-destructive `patchmgr -precheck` (a.k.a. -check_prereq) phase, which validates
# that a patch CAN be applied without applying it. It is reversible/no-op by nature.
#
# It DELIBERATELY REFUSES to apply patches. The actual patch APPLY (cells -patch,
# switch firmware upgrade, dbnodeupdate/compute patch, rolling reboots) is TIER 3,
# DESTRUCTIVE, and lives in references/runbooks.md#exadata-patching behind
# require_approval_token. "When in doubt, runbook."
#
# Mechanism: script (host). patchmgr/dbnodeupdate/cellcli are OS binaries SQLcl MCP
# cannot run (restrict level 4). A future guarded "oracle-dba-ops" MCP can front the
# precheck as a T2 tool and route the apply to the T3 runbook gate.
#
#   --dry-run (DEFAULT) print the exact patchmgr precheck command(s); run nothing.
#   --execute           run patchmgr -precheck for the chosen component, then postcheck.
#
# Args:
#   --component cells|switch|compute   (required)
#   --patch-dir <dir>     unzipped patch directory (must exist)
#   --target-list <file>  patchmgr group file of hostnames (cells/switches/nodes)
#   --help
#
# Env (never credentials; patchmgr uses key-based SSH set up out of band):
#   ODB_PATCHMGR_BIN      path to patchmgr (default: patchmgr on PATH)
#
# Idempotent: precheck is read-only and safe to repeat. Exit: 0 ok/noop, 2 usage,
# 3 precheck (inputs missing), 5 dry-run guard, 7 postcheck (precheck reported NOT ready).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="patch-precheck-l2"
TIER="T2"
RUNBOOK="references/runbooks.md#exadata-patching"

PATCHMGR_BIN="${ODB_PATCHMGR_BIN:-patchmgr}"
COMPONENT=""
PATCH_DIR=""
TARGET_LIST=""

usage() { sed -n '2,40p' "$0" >&2; }

print_banner "$TIER" REVERSIBLE "patchmgr PRECHECK only ; --dry-run default ; APPLY is T3 runbook"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --component)   COMPONENT="${2:?value required}"; shift 2 ;;
    --patch-dir)   PATCH_DIR="${2:?value required}"; shift 2 ;;
    --target-list) TARGET_LIST="${2:?value required}"; shift 2 ;;
    --dry-run|--execute) shift ;;            # consumed by require_dry_run below
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "$@"

case "$COMPONENT" in
  cells|switch|compute) : ;;
  *) log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--component must be one of: cells, switch, compute"
     exit "$EX_USAGE" ;;
esac

# Build the exact, read-only precheck command for the chosen component.
# These are the standard patchmgr precheck invocations; -precheck never applies.
build_precheck_cmd() {
  case "$COMPONENT" in
    cells)
      # Storage cell software precheck (rolling-aware). -patch_check_prereq alias: -precheck.
      printf '%s -cells %q -patch_check_prereq -rolling -log_dir %q' \
        "$PATCHMGR_BIN" "${TARGET_LIST:-/opt/oracle.SupportTools/onecommand/cell_group}" "${PATCH_DIR:+$PATCH_DIR}" ;;
    switch)
      # RoCE/IB switch firmware precheck.
      printf '%s -ibswitches %q -ibswitch_precheck -upgrade' \
        "$PATCHMGR_BIN" "${TARGET_LIST:-/opt/oracle.SupportTools/onecommand/ibswitch_group}" ;;
    compute)
      # Compute (db) node precheck via patchmgr dbnodeupdate orchestration.
      printf '%s -dbnodes %q -precheck -iso_repo %q -target_version <VERSION>' \
        "$PATCHMGR_BIN" "${TARGET_LIST:-/opt/oracle.SupportTools/onecommand/dbs_group}" "${PATCH_DIR:+$PATCH_DIR}" ;;
  esac
}

PRECHECK_CMD="$(build_precheck_cmd)"

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] Component: $COMPONENT" >&2
  echo "[dry-run] Would run the READ-ONLY patchmgr precheck:" >&2
  echo "  $PRECHECK_CMD" >&2
  echo "[dry-run] NOTE: this wrapper NEVER applies patches. The APPLY phase is TIER 3:" >&2
  echo "          see $RUNBOOK (require_approval_token, rolling reboots, rollback)." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop component="$COMPONENT" -- "dry-run: printed patchmgr precheck command; ran nothing"
  exit "$EX_OK"
fi

# --execute: validate inputs, then actually run the precheck (still non-destructive).
if ! command -v "$PATCHMGR_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "patchmgr binary '$PATCHMGR_BIN' not found"
  exit "$EX_PRECHECK"
fi
if [ -n "$PATCH_DIR" ] && [ ! -d "$PATCH_DIR" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "patch dir not found: $PATCH_DIR"
  exit "$EX_PRECHECK"
fi
if [ -n "$TARGET_LIST" ] && [ ! -f "$TARGET_LIST" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "target list file not found: $TARGET_LIST"
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok component="$COMPONENT" -- "running patchmgr precheck (read-only readiness assessment)"

set +e
OUT="$(eval "$PRECHECK_CMD" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

# postcheck: precheck output should indicate SUCCESS/PASSED and no FAILED/ERROR lines.
verify_ready() {
  printf '%s' "$OUT" | grep -Eqi 'SUCCESS|passed|prerequisite check.*ok' \
    && ! printf '%s' "$OUT" | grep -Eqi 'FAILED|ERROR|not ready|prereq.*fail'
}
if [ "$rc" -ne 0 ] || ! postcheck "$SKILL" "$TASK" "$TIER" "patch precheck reports READY" -- verify_ready; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" component="$COMPONENT" -- "patch precheck reported NOT ready or errored (rc=$rc); resolve findings before the T3 apply runbook"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false patch_precheck_ready 1
log_event "$SKILL" "$TASK" "$TIER" false ok component="$COMPONENT" -- "patch precheck PASSED; apply remains TIER 3 (see $RUNBOOK)"
exit "$EX_OK"
