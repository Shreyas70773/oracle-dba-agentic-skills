#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Data-masking / subsetting wrapper for Oracle 19c & 23ai, EE (NON-PROD ONLY).
#
# What it does:
#   Wraps the two masking SQLs behind the standard dry-run-default contract:
#     * dry-run (DEFAULT)  -> sql/mask_preview.sql  (T1, read-only): prints the plan +
#                            the non-prod guard evaluation; changes NOTHING.
#     * --execute          -> sql/mask_apply.sql    (T2): applies the ruleset. The apply
#                            SQL is irreversible at the data level (PII destruction), so
#                            it ALSO enforces, in the database:
#                              (1) unconditional %PROD%/%PRD% DB_UNIQUE_NAME refusal,
#                              (2) a recognised non-prod ENV_TAG AND a registered NONPROD
#                                  marker (DATABASE_PROPERTIES ODB_NONPROD_MARKER),
#                              (3) CONFIRM_APPLY=APPLY before it COMMITs.
#   This wrapper passes CONFIRM_APPLY=APPLY only on --execute; on dry-run it runs the
#   preview only. Idempotent: masking techniques converge; SUBSET deletes converge.
#
# SAFETY: masking must NEVER run in production. The CLI --env-tag is a POSITIVE
#   assertion only; it can NEVER neutralize the in-DB prod-name refusal. The real
#   protection is layered in sql/mask_apply.sql (see its header). Rollback at the data
#   level is by re-cloning / re-refreshing the non-prod environment from source.
#
# Usage:
#   data_mask_subset.sh --ruleset NONPROD_DEFAULT --env-tag TEST            # preview (default)
#   data_mask_subset.sh --ruleset NONPROD_DEFAULT --env-tag TEST --execute  # apply (gated in-DB)
#
# Options:
#   --ruleset NAME       named ruleset in ODB_MASK_RULES (required)
#   --env-tag TAG        non-prod tag: TEST|DEV|QA|STAGE|NONPROD (required)
#   --execute / --dry-run   act / preview (preview is default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="cloning"
TASK="data-mask-subset"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "data masking/subset (NON-PROD only) ; --dry-run default ; --execute to act"

usage() { sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

RULESET=""
ENV_TAG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ruleset)  RULESET="${2:?}"; shift 2 ;;
    --env-tag)  ENV_TAG="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
if [ -z "$RULESET" ]; then
  echo "ERROR: --ruleset is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --ruleset"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$ENV_TAG" | tr '[:lower:]' '[:upper:]')" in
  TEST|DEV|QA|STAGE|NONPROD) : ;;
  *) echo "ERROR: --env-tag must be a non-prod tag (TEST|DEV|QA|STAGE|NONPROD)." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad/missing --env-tag"
     exit "$EX_USAGE" ;;
esac

ENV_TAG_UC="$(printf '%s' "$ENV_TAG" | tr '[:lower:]' '[:upper:]')"

# ---- DRY-RUN path: T1 preview only (read-only) ----------------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] masking PREVIEW for ruleset $RULESET (no changes) -----" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop ruleset="$RULESET" env="$ENV_TAG_UC" -- "dry-run preview; --execute to apply"
  connect_db "$SKILL" "$TASK" \
    "DEFINE RULESET=$RULESET DEFINE ENV_TAG=$ENV_TAG_UC @$SQL_DIR/mask_preview.sql"
  exit "$EX_OK"
fi

# ---- EXECUTE path: T2 apply (gated hard in-DB) ----------------------------------
# Precheck: run the preview first so the non-prod guard evaluation + plan are logged
# before any mutation. If the connection/preview fails, abort before applying.
mask_precheck() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE RULESET=$RULESET DEFINE ENV_TAG=$ENV_TAG_UC @$SQL_DIR/mask_preview.sql"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "masking preview (non-prod guard + plan)" -- mask_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok ruleset="$RULESET" env="$ENV_TAG_UC" -- "applying masking ruleset (CONFIRM_APPLY=APPLY)"
# mask_apply.sql enforces the prod-name refusal, the registered NONPROD marker, and the
# CONFIRM_APPLY gate; WHENEVER SQLERROR EXIT 1 surfaces a refusal as a non-zero connect rc.
if ! connect_db "$SKILL" "$TASK" \
      "DEFINE RULESET=$RULESET DEFINE ENV_TAG=$ENV_TAG_UC DEFINE CONFIRM_APPLY=APPLY @$SQL_DIR/mask_apply.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" ruleset="$RULESET" -- "mask apply failed or was refused in-DB"
  exit "$EX_GENERAL"
fi

# Postcheck: re-run the preview; converged rules show ~0 matching rows.
if ! postcheck "$SKILL" "$TASK" "$TIER" "masking converged (preview re-run)" -- mask_precheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false data_mask_subset_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok ruleset="$RULESET" env="$ENV_TAG_UC" -- "masking apply complete"
exit "$EX_OK"
