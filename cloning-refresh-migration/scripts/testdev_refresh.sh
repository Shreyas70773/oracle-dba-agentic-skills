#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Test / Dev environment refresh ORCHESTRATOR for Oracle 19c & 23ai, EE.
#
# What it does:
#   One command to refresh a non-prod environment from a source, choosing a strategy:
#     * pdb     : refresh a refreshable-clone PDB           -> delegates to pdb_clone_refresh.sh --op refresh
#     * schema  : Data Pump schema import refresh           -> delegates to schema_refresh.sh
#   Then OPTIONALLY runs post-refresh data masking/subsetting (non-prod hygiene)
#     -> delegates to data_mask_subset.sh.
#   Pure orchestration: every real action goes through the sibling T2 scripts, so
#   dry-run/precheck/postcheck/logging are all inherited. This wrapper adds a
#   single env-level guard, ordered execution, and aggregate logging.
#
#   Idempotent: re-running after a successful refresh re-invokes the children, which
#   each no-op when already current. Dry-run is DEFAULT and is propagated to children.
#
# SAFETY: refuses to run against a clearly-production environment (--env-tag must be a
#   non-prod tag, and an explicit --i-understand is required because this OVERWRITES the
#   target environment's data).
#
# Usage:
#   testdev_refresh.sh --strategy pdb    --target SALES_TEST --env-tag TEST --i-understand [--mask RULESET] [--execute]
#   testdev_refresh.sh --strategy schema --directory DPDIR --dumpfile d.dmp --schemas HR \
#       --remap-schema HR:HR --env-tag DEV --i-understand --mask NONPROD_DEFAULT --execute
#
# Options:
#   --strategy pdb|schema      refresh mechanism (required)
#   --target NAME              target PDB (pdb strategy)
#   --env-tag TAG              non-prod tag: TEST|DEV|QA|STAGE|NONPROD (required)
#   --i-understand             acknowledge this OVERWRITES the target env (required to act)
#   --mask RULESET             after refresh, apply masking ruleset (optional)
#   --directory / --dumpfile / --schemas / --remap-schema / --remap-tablespace
#                              passed through to schema strategy
#   --execute / --dry-run      act / preview (preview is default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="cloning"
TASK="testdev-refresh"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "test/dev refresh orchestrator ; --dry-run default ; --execute to act"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

STRATEGY=""
TARGET=""
ENV_TAG=""
I_UNDERSTAND="no"
MASK_RULESET=""
DIRECTORY=""
DUMPFILE=""
SCHEMAS=""
REMAP_SCHEMA=""
REMAP_TS=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --strategy)         STRATEGY="${2:?}"; shift 2 ;;
    --target)           TARGET="${2:?}"; shift 2 ;;
    --env-tag)          ENV_TAG="${2:?}"; shift 2 ;;
    --i-understand)     I_UNDERSTAND="yes"; shift ;;
    --mask)             MASK_RULESET="${2:?}"; shift 2 ;;
    --directory)        DIRECTORY="${2:?}"; shift 2 ;;
    --dumpfile)         DUMPFILE="${2:?}"; shift 2 ;;
    --schemas)          SCHEMAS="${2:?}"; shift 2 ;;
    --remap-schema)     REMAP_SCHEMA="${2:?}"; shift 2 ;;
    --remap-tablespace) REMAP_TS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)          usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# Compute the flag to propagate to children (mirror our own mode).
if [ "$ODB_DRY_RUN" = false ]; then CHILD_FLAG="--execute"; else CHILD_FLAG="--dry-run"; fi

# ---- validate ----
case "$STRATEGY" in
  pdb|schema) : ;;
  *) echo "ERROR: --strategy must be pdb|schema." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad/missing --strategy"
     exit "$EX_USAGE" ;;
esac
case "$(printf '%s' "$ENV_TAG" | tr '[:lower:]' '[:upper:]')" in
  TEST|DEV|QA|STAGE|NONPROD) : ;;
  *) echo "ERROR: --env-tag must be a non-prod tag (TEST|DEV|QA|STAGE|NONPROD)." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad/missing --env-tag"
     exit "$EX_USAGE" ;;
esac

# The "I understand this overwrites the env" gate only blocks REAL execution.
if [ "$ODB_DRY_RUN" = false ] && [ "$I_UNDERSTAND" != "yes" ]; then
  echo "ERROR: refusing to refresh (overwrite) a real environment without --i-understand." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "missing --i-understand for execute"
  exit "$EX_USAGE"
fi

# Fail closed: if masking was requested, the masker wrapper MUST exist, or a refresh
# could succeed and leave an UNMASKED non-prod copy with live PII.
MASK_SCRIPT="$SCRIPT_DIR/data_mask_subset.sh"
if [ -n "$MASK_RULESET" ] && [ ! -x "$MASK_SCRIPT" ] && [ ! -f "$MASK_SCRIPT" ]; then
  echo "ERROR: --mask requested but masker not found: $MASK_SCRIPT" >&2
  echo "Refusing to refresh: a successful refresh would leave an UNMASKED copy." >&2
  echo "Install scripts/data_mask_subset.sh, or run sql/mask_preview.sql + sql/mask_apply.sql" >&2
  echo "by hand (see references/runbooks.md#mask)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "masker missing; refusing to refresh with --mask"
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok strategy="$STRATEGY" env="$ENV_TAG" mask="${MASK_RULESET:-none}" -- "orchestrating test/dev refresh"

# ---- step 1: refresh ----
if [ "$STRATEGY" = "pdb" ]; then
  if [ -z "$TARGET" ]; then
    echo "ERROR: --strategy pdb requires --target." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --target"
    exit "$EX_USAGE"
  fi
  "$SCRIPT_DIR/pdb_clone_refresh.sh" --op refresh --target "$TARGET" "$CHILD_FLAG"
  REFRESH_RC=$?
else
  for req in DIRECTORY:--directory DUMPFILE:--dumpfile SCHEMAS:--schemas; do
    var="${req%%:*}"; flag="${req##*:}"
    if [ -z "${!var}" ]; then
      echo "ERROR: --strategy schema requires $flag." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing $flag"
      exit "$EX_USAGE"
    fi
  done
  SCHEMA_ARGS=(--directory "$DIRECTORY" --dumpfile "$DUMPFILE" --schemas "$SCHEMAS")
  [ -n "$REMAP_SCHEMA" ] && SCHEMA_ARGS+=(--remap-schema "$REMAP_SCHEMA")
  [ -n "$REMAP_TS" ]     && SCHEMA_ARGS+=(--remap-tablespace "$REMAP_TS")
  "$SCRIPT_DIR/schema_refresh.sh" "${SCHEMA_ARGS[@]}" "$CHILD_FLAG"
  REFRESH_RC=$?
fi

if [ "$REFRESH_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$REFRESH_RC" strategy="$STRATEGY" -- "refresh step failed"
  exit "$REFRESH_RC"
fi

# ---- step 2: optional masking (non-prod hygiene) ----
if [ -n "$MASK_RULESET" ]; then
  "$MASK_SCRIPT" --ruleset "$MASK_RULESET" --env-tag "$ENV_TAG" "$CHILD_FLAG"
  MASK_RC=$?
  if [ "$MASK_RC" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$MASK_RC" ruleset="$MASK_RULESET" -- "masking step failed"
    exit "$MASK_RC"
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" testdev_refresh_rc 0
log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok strategy="$STRATEGY" env="$ENV_TAG" -- "test/dev refresh orchestration complete"
exit "$EX_OK"
