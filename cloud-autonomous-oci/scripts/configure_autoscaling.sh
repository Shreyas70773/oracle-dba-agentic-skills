#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# configure_autoscaling.sh - Configure compute (and optionally storage) auto-scaling for
# an OCI Autonomous Database. Reversible (a flag can be toggled back), low blast-radius
# (no data destroyed; ADB stays online), dry-run by default, logged, with a postcheck.
#
#   --dry-run (DEFAULT) print the `oci db autonomous-database update` plan; change nothing.
#   --execute           apply the auto-scaling change if it differs from current.
#
# IDEMPOTENT: reads current compute (and storage) auto-scaling flags first. If they
#   already match the desired state, logs outcome=noop and exits 0 (no update issued).
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_OCI_BIN          oci CLI binary (default 'oci')
#   ODB_ADB_OCID         Autonomous DB OCID (required; or --adb-ocid)
#   ODB_AUTOSCALE        true|false desired compute auto-scaling (default true; or --compute)
#   ODB_AUTOSCALE_STOR   true|false desired storage auto-scaling (default unchanged; or --storage)
#
# SECRETS: none. OCI auth = host OCI CLI config / instance principal; never passed here.
# Note: ADB compute auto-scaling lets ECPU burst up to 3x the base; storage auto-scaling
# lets allocated storage grow up to 3x. Toggling is online and reversible.
#
# Runs against OCI ADB for both 19c and 23ai. Behaviour-equivalent to .ps1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="cloud-oci"
TASK="configure-autoscaling"
TIER="T2"

OCI_BIN="${ODB_OCI_BIN:-oci}"
ADB_OCID="${ODB_ADB_OCID:-}"
COMPUTE="${ODB_AUTOSCALE:-true}"
STORAGE="${ODB_AUTOSCALE_STOR:-}"   # empty = leave storage auto-scaling unchanged

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--adb-ocid OCID] [--compute true|false] [--storage true|false]
  --compute true|false  desired compute (ECPU) auto-scaling (default $COMPUTE).
  --storage true|false  desired storage auto-scaling (omit to leave unchanged).
  --dry-run (DEFAULT)   print the update plan; change nothing.
  --execute             apply the change if it differs from current (idempotent).
Secrets: none. OCI auth comes from the host OCI CLI config / instance principal.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adb-ocid)  ADB_OCID="${2:?}"; shift 2 ;;
    --compute)   COMPUTE="${2:?}"; shift 2 ;;
    --storage)   STORAGE="${2:?}"; shift 2 ;;
    --dry-run|--execute) shift ;;
    --help|-h)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "OCI auto-scaling configuration ; --dry-run default, --execute to act"
require_dry_run "$@"

if ! _odb_assert_no_plaintext_secret "$ADB_OCID"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-credential pattern in --adb-ocid"
  exit "$EX_SECRET"
fi

[ -n "$ADB_OCID" ] || { log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --adb-ocid (or ODB_ADB_OCID)"; usage; exit "$EX_USAGE"; }

for v in "$COMPUTE" "${STORAGE:-true}"; do
  case "$v" in true|false) : ;; *) log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "auto-scaling flags must be true|false"; exit "$EX_USAGE" ;; esac
done

if ! command -v "$OCI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "OCI CLI '$OCI_BIN' not found"
  exit "$EX_CONNECT"
fi

# --- Read current flags (idempotency probe) ----------------------------------
current_compute() {
  "$OCI_BIN" db autonomous-database get --autonomous-database-id "$ADB_OCID" \
    --query 'data."is-auto-scaling-enabled"' --raw-output 2>/dev/null || true
}
current_storage() {
  "$OCI_BIN" db autonomous-database get --autonomous-database-id "$ADB_OCID" \
    --query 'data."is-auto-scaling-for-storage-enabled"' --raw-output 2>/dev/null || true
}

set +e
CUR_C="$(current_compute)"
CUR_S="$(current_storage)"
set -e

need_change="no"
[ "$CUR_C" != "$COMPUTE" ] && need_change="yes"
if [ -n "$STORAGE" ] && [ "$CUR_S" != "$STORAGE" ]; then need_change="yes"; fi

if [ "$need_change" = "no" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop compute="$COMPUTE" storage="${STORAGE:-unchanged}" -- "auto-scaling already at desired state; idempotent no-op"
  echo "[noop] auto-scaling already compute=$COMPUTE storage=${STORAGE:-unchanged}. Nothing to do." >&2
  exit "$EX_OK"
fi

# Build the update argument array.
build_update_args() {
  UPDATE_ARGS=(
    db autonomous-database update
    --autonomous-database-id "$ADB_OCID"
    --is-auto-scaling-enabled "$COMPUTE"
    --force
    --wait-for-state AVAILABLE
  )
  if [ -n "$STORAGE" ]; then
    UPDATE_ARGS+=( --is-auto-scaling-for-storage-enabled "$STORAGE" )
  fi
}
build_update_args

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] current compute=${CUR_C:-<unknown>} storage=${CUR_S:-<unknown>} -> desired compute=$COMPUTE storage=${STORAGE:-unchanged}" >&2
  echo "[dry-run] Would run:" >&2
  printf '  %s' "$OCI_BIN" >&2
  for a in "${UPDATE_ARGS[@]}"; do printf ' %q' "$a" >&2; done
  printf '\n' >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop compute="$COMPUTE" storage="${STORAGE:-unchanged}" -- "dry-run: printed auto-scaling update plan; changed nothing"
  exit "$EX_OK"
fi

# --- Execute path ------------------------------------------------------------
log_event "$SKILL" "$TASK" "$TIER" false ok compute="$COMPUTE" storage="${STORAGE:-unchanged}" -- "updating Autonomous DB auto-scaling"

set +e
OUT="$("$OCI_BIN" "${UPDATE_ARGS[@]}" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$rc" -- "auto-scaling update failed"
  exit "$EX_GENERAL"
fi

# Postcheck: flags now match desired.
verify_flags() {
  local c s; c="$(current_compute)"; s="$(current_storage)"
  [ "$c" = "$COMPUTE" ] || return 1
  if [ -n "$STORAGE" ] && [ "$s" != "$STORAGE" ]; then return 1; fi
  return 0
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "auto-scaling at desired state" -- verify_flags; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "update ran but flags not at desired state"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false autoscaling_compute_enabled "$COMPUTE"
log_event "$SKILL" "$TASK" "$TIER" false ok compute="$COMPUTE" storage="${STORAGE:-unchanged}" -- "auto-scaling configured"
exit "$EX_OK"
