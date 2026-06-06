#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_iam_policy.sh - Manage an OCI IAM policy that governs database access (e.g. who
# may manage/operate Autonomous/Base DBs, Vault secrets, backups). Reversible (a policy's
# statements can be reverted; the policy can be deleted), dry-run by default, logged, with
# a control-plane postcheck. The DESIRED statements come from a versioned policy file -
# this is policy-as-code, never ad-hoc grants.
#
#   --dry-run (DEFAULT) print the create/update plan + a diff of statements; change nothing.
#   --execute           create the policy (if absent) or update its statements (if changed).
#
# IDEMPOTENT: looks up the policy by --name in the compartment. If absent -> create. If
#   present and its statements already equal the desired file -> outcome=noop, exit 0. If
#   present but different -> update-statements (reversible). Never deletes here (delete is
#   a T3 escape hatch in references/runbooks.md#iam-policy-remove).
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_OCI_BIN           oci CLI binary (default 'oci')
#   ODB_COMPARTMENT_OCID  compartment the policy lives in (required; or --compartment-ocid)
#   ODB_IAM_POLICY_NAME   policy name (required; or --name)
#   ODB_IAM_STATEMENTS    path to a JSON array file of policy statements (required; or --statements-file)
#   ODB_IAM_DESCRIPTION   policy description (optional; or --description)
#
# SECRETS: none. OCI auth = host OCI CLI config / instance principal; never passed here.
# A statements file contains POLICY TEXT (e.g. "Allow group DBAdmins to manage
# autonomous-databases in compartment Prod"), never credentials.
#
# Runs against OCI IAM (version-neutral re Oracle 19c/23ai). Behaviour-equivalent to .ps1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="cloud-oci"
TASK="manage-iam-policy"
TIER="T2"

OCI_BIN="${ODB_OCI_BIN:-oci}"
COMPARTMENT="${ODB_COMPARTMENT_OCID:-}"
POLICY_NAME="${ODB_IAM_POLICY_NAME:-}"
STMT_FILE="${ODB_IAM_STATEMENTS:-}"
DESCRIPTION="${ODB_IAM_DESCRIPTION:-managed by oracle-dba-cloud-autonomous-oci (policy-as-code)}"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--compartment-ocid OCID] --name NAME --statements-file PATH [--description TEXT]
  --statements-file PATH  JSON array of OCI policy statement strings (the DESIRED state).
  --dry-run (DEFAULT)     print the create/update plan + statement diff; change nothing.
  --execute               create the policy if absent, or update statements if changed (idempotent).
Reversible: never deletes (policy removal is T3 -> references/runbooks.md#iam-policy-remove).
Secrets: none. OCI auth comes from the host OCI CLI config / instance principal.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --compartment-ocid) COMPARTMENT="${2:?}"; shift 2 ;;
    --name)             POLICY_NAME="${2:?}"; shift 2 ;;
    --statements-file)  STMT_FILE="${2:?}"; shift 2 ;;
    --description)      DESCRIPTION="${2:?}"; shift 2 ;;
    --dry-run|--execute) shift ;;
    --help|-h)          usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "OCI IAM policy management (policy-as-code) ; --dry-run default, --execute to act"
require_dry_run "$@"

if ! _odb_assert_no_plaintext_secret "$COMPARTMENT" "$POLICY_NAME"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-credential pattern in an argument"
  exit "$EX_SECRET"
fi

for pair in "compartment:$COMPARTMENT" "name:$POLICY_NAME" "statements-file:$STMT_FILE"; do
  key="${pair%%:*}"; val="${pair#*:}"
  [ -n "$val" ] || { log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required input: $key"; usage; exit "$EX_USAGE"; }
done

if [ ! -f "$STMT_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "statements file not found: $STMT_FILE"
  exit "$EX_USAGE"
fi

if ! command -v "$OCI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "OCI CLI '$OCI_BIN' not found"
  exit "$EX_CONNECT"
fi

# Normalise a JSON statements array to a sorted, whitespace-stripped form for diffing.
# Prefer jq when present; otherwise a tolerant fallback (extract quoted strings, sort).
normalise_stmts() {
  if command -v jq >/dev/null 2>&1; then
    jq -S '.[] | ascii_downcase' "$1" 2>/dev/null | sort
  else
    grep -oE '"[^"]+"' "$1" | tr 'A-Z' 'a-z' | sort
  fi
}

# --- Look up the existing policy by name (idempotency probe) -----------------
policy_id() {
  "$OCI_BIN" iam policy list --compartment-id "$COMPARTMENT" --name "$POLICY_NAME" \
    --query 'data[0].id' --raw-output 2>/dev/null || true
}

set +e
PID="$(policy_id)"
set -e

DESIRED="$(normalise_stmts "$STMT_FILE")"

ACTION="create"
if [ -n "$PID" ] && [ "$PID" != "null" ]; then
  # Existing -> compare statements.
  set +e
  CUR_RAW="$("$OCI_BIN" iam policy get --policy-id "$PID" --query 'data.statements' 2>/dev/null)"
  set -e
  CUR_TMP="$(mktemp)"; trap 'rm -f "$CUR_TMP"' EXIT
  printf '%s' "$CUR_RAW" > "$CUR_TMP"
  CURRENT="$(normalise_stmts "$CUR_TMP")"
  if [ "$CURRENT" = "$DESIRED" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop policy="$POLICY_NAME" -- "policy statements already match desired; idempotent no-op"
    echo "[noop] policy '$POLICY_NAME' statements already match the desired file. Nothing to do." >&2
    exit "$EX_OK"
  fi
  ACTION="update"
fi

# Build the create/update argument array.
build_args() {
  if [ "$ACTION" = "create" ]; then
    OCI_ARGS=(
      iam policy create
      --compartment-id "$COMPARTMENT"
      --name "$POLICY_NAME"
      --description "$DESCRIPTION"
      --statements "file://$STMT_FILE"
    )
  else
    OCI_ARGS=(
      iam policy update
      --policy-id "$PID"
      --statements "file://$STMT_FILE"
      --force
    )
  fi
}
build_args

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] action=$ACTION policy=$POLICY_NAME" >&2
  if [ "$ACTION" = "update" ]; then
    echo "[dry-run] statements DIFFER from current; the update would set them to $STMT_FILE." >&2
  fi
  echo "[dry-run] Would run:" >&2
  printf '  %s' "$OCI_BIN" >&2
  for a in "${OCI_ARGS[@]}"; do printf ' %q' "$a" >&2; done
  printf '\n' >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop action="$ACTION" policy="$POLICY_NAME" -- "dry-run: printed IAM policy $ACTION plan; changed nothing"
  exit "$EX_OK"
fi

# --- Execute path ------------------------------------------------------------
log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" policy="$POLICY_NAME" -- "applying IAM policy ($ACTION)"

set +e
OUT="$("$OCI_BIN" "${OCI_ARGS[@]}" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$rc" action="$ACTION" -- "IAM policy $ACTION failed"
  exit "$EX_GENERAL"
fi

# Postcheck: policy now exists and its statements match the desired file.
verify_policy() {
  local pid; pid="$(policy_id)"
  [ -n "$pid" ] && [ "$pid" != "null" ] || return 1
  local raw tmp cur
  raw="$("$OCI_BIN" iam policy get --policy-id "$pid" --query 'data.statements' 2>/dev/null)"
  tmp="$(mktemp)"; printf '%s' "$raw" > "$tmp"
  cur="$(normalise_stmts "$tmp")"; rm -f "$tmp"
  [ "$cur" = "$DESIRED" ]
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "policy statements match desired" -- verify_policy; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "policy applied but statements do not match desired"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false iam_policy_applied 1
log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" policy="$POLICY_NAME" -- "IAM policy applied and verified"
exit "$EX_OK"
