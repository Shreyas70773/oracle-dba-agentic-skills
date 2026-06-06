#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# provision_autonomous_db.sh - Provision an Autonomous Database (ATP/ADW) in OCI via the
# OCI CLI. Reversible (an ADB can be terminated), low blast-radius (new resource only),
# dry-run by default, fully logged, with an OCI control-plane postcheck.
#
#   --dry-run (DEFAULT) print the exact `oci db autonomous-database create` plan; change nothing.
#   --execute           create the ADB (idempotent: NO-OP if an ADB with the same
#                       --display-name already exists in the compartment), then wait for
#                       AVAILABLE and postcheck the lifecycle state.
#
# IDEMPOTENT: before creating, lists ADBs in the compartment and matches --display-name.
# If a non-TERMINATED match exists, logs outcome=noop and exits 0 (no second create).
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_OCI_BIN            oci CLI binary (default 'oci')
#   ODB_COMPARTMENT_OCID   target compartment OCID (required; or --compartment-ocid)
#   ODB_ADB_DISPLAY_NAME   display name (required; or --display-name)
#   ODB_ADB_DBNAME         DB name, A-Z0-9, <=30 chars (required; or --db-name)
#   ODB_ADB_WORKLOAD       OLTP|DW|AJD|APEX (default OLTP -> ATP)
#   ODB_ADB_ECPU           ECPU count (default 2; min 2 on ECPU model)
#   ODB_ADB_STORAGE_GB     storage in GB (default 20)
#   ODB_ADB_LICENSE        LICENSE_INCLUDED|BRING_YOUR_OWN_LICENSE (default BRING_YOUR_OWN_LICENSE)
#   ODB_ADB_DBVERSION      19c|23ai (default 23ai)
#   ODB_ADB_AUTOSCALE      true|false ECPU auto-scaling at create (default false)
#
# SECRETS: the ADB ADMIN password is NEVER passed on argv/env/file. The OCI CLI reads it
# from a wallet/secret reference: set ODB_ADMIN_PASSWORD_SECRET_OCID to an OCI Vault
# secret OCID and this script passes `--admin-password-secret-id` (wallet-resolved). If
# that env is unset in --execute mode the script STOPS with EX_SECRET (8) rather than
# prompting for or embedding a plaintext password.
#
# Runs against OCI for both 19c and 23ai ADB. Behaviour-equivalent to .ps1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="cloud-oci"
TASK="provision-adb"
TIER="T2"

OCI_BIN="${ODB_OCI_BIN:-oci}"
COMPARTMENT="${ODB_COMPARTMENT_OCID:-}"
DISPLAY_NAME="${ODB_ADB_DISPLAY_NAME:-}"
DB_NAME="${ODB_ADB_DBNAME:-}"
WORKLOAD="${ODB_ADB_WORKLOAD:-OLTP}"
ECPU="${ODB_ADB_ECPU:-2}"
STORAGE_GB="${ODB_ADB_STORAGE_GB:-20}"
LICENSE="${ODB_ADB_LICENSE:-BRING_YOUR_OWN_LICENSE}"
DBVERSION="${ODB_ADB_DBVERSION:-23ai}"
AUTOSCALE="${ODB_ADB_AUTOSCALE:-false}"
PW_SECRET="${ODB_ADMIN_PASSWORD_SECRET_OCID:-}"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--compartment-ocid OCID] [--display-name NAME]
          [--db-name NAME] [--workload OLTP|DW|AJD|APEX] [--ecpu N] [--storage-gb N]
          [--db-version 19c|23ai] [--autoscale true|false]
  --dry-run (DEFAULT) print the create plan; change nothing.
  --execute           create the ADB if it does not already exist (idempotent by display-name).
Secrets: ADMIN password comes from an OCI Vault secret (ODB_ADMIN_PASSWORD_SECRET_OCID),
never plaintext on argv/env/file.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --compartment-ocid) COMPARTMENT="${2:?}"; shift 2 ;;
    --display-name)     DISPLAY_NAME="${2:?}"; shift 2 ;;
    --db-name)          DB_NAME="${2:?}"; shift 2 ;;
    --workload)         WORKLOAD="${2:?}"; shift 2 ;;
    --ecpu)             ECPU="${2:?}"; shift 2 ;;
    --storage-gb)       STORAGE_GB="${2:?}"; shift 2 ;;
    --db-version)       DBVERSION="${2:?}"; shift 2 ;;
    --autoscale)        AUTOSCALE="${2:?}"; shift 2 ;;
    --dry-run|--execute) shift ;;
    --help|-h)          usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "OCI Autonomous DB provisioning ; --dry-run default, --execute to act"
# require_dry_run defaults to dry-run; it flips to execute ONLY if --execute is in argv.
require_dry_run "$@"

# Refuse plaintext secrets anywhere in the meaningful inputs.
if ! _odb_assert_no_plaintext_secret "$COMPARTMENT" "$DISPLAY_NAME" "$DB_NAME" "$PW_SECRET"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-credential pattern in an argument"
  exit "$EX_SECRET"
fi

# Required inputs.
for pair in "compartment:$COMPARTMENT" "display-name:$DISPLAY_NAME" "db-name:$DB_NAME"; do
  key="${pair%%:*}"; val="${pair#*:}"
  if [ -z "$val" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required input: $key"
    usage; exit "$EX_USAGE"
  fi
done

if ! command -v "$OCI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "OCI CLI '$OCI_BIN' not found"
  exit "$EX_CONNECT"
fi

# --- Idempotency probe: does an ADB with this display-name already exist? ----
existing_state() {
  "$OCI_BIN" db autonomous-database list \
    --compartment-id "$COMPARTMENT" \
    --display-name "$DISPLAY_NAME" \
    --query "data[?\"lifecycle-state\"!='TERMINATED'] | [0].\"lifecycle-state\"" \
    --raw-output 2>/dev/null || true
}

set +e
STATE="$(existing_state)"
set -e
if [ -n "$STATE" ] && [ "$STATE" != "null" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop existing_state="$STATE" display_name="$DISPLAY_NAME" -- "ADB already exists; idempotent no-op"
  echo "[noop] ADB '$DISPLAY_NAME' already exists (state=$STATE). Nothing to do." >&2
  exit "$EX_OK"
fi

# Build the create argument array (no shell metacharacters; discrete args).
build_create_args() {
  CREATE_ARGS=(
    db autonomous-database create
    --compartment-id "$COMPARTMENT"
    --display-name "$DISPLAY_NAME"
    --db-name "$DB_NAME"
    --db-workload "$WORKLOAD"
    --compute-model ECPU
    --compute-count "$ECPU"
    --data-storage-size-in-gbs "$STORAGE_GB"
    --license-model "$LICENSE"
    --db-version "$DBVERSION"
    --is-auto-scaling-enabled "$AUTOSCALE"
    --wait-for-state AVAILABLE
  )
  # Wallet/secret-resolved ADMIN password only — never a literal.
  if [ -n "$PW_SECRET" ]; then
    CREATE_ARGS+=( --admin-password-secret-id "$PW_SECRET" )
  fi
}
build_create_args

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] Would run (admin password resolved from OCI Vault secret, never shown):" >&2
  printf '  %s' "$OCI_BIN" >&2
  for a in "${CREATE_ARGS[@]}"; do printf ' %q' "$a" >&2; done
  printf '\n' >&2
  if [ -z "$PW_SECRET" ]; then
    echo "[dry-run] NOTE: ODB_ADMIN_PASSWORD_SECRET_OCID is unset; --execute will STOP (EX_SECRET) until a wallet/Vault secret is provided." >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop display_name="$DISPLAY_NAME" workload="$WORKLOAD" ecpu="$ECPU" storage_gb="$STORAGE_GB" db_version="$DBVERSION" -- "dry-run: printed ADB create plan; changed nothing"
  exit "$EX_OK"
fi

# --- Execute path ------------------------------------------------------------
if [ -z "$PW_SECRET" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refusing to create ADB without a wallet/Vault ADMIN-password secret (set ODB_ADMIN_PASSWORD_SECRET_OCID)"
  exit "$EX_SECRET"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok display_name="$DISPLAY_NAME" workload="$WORKLOAD" ecpu="$ECPU" -- "creating Autonomous Database (waiting for AVAILABLE)"

set +e
OUT="$("$OCI_BIN" "${CREATE_ARGS[@]}" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$rc" -- "ADB create failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the new ADB is present and AVAILABLE.
verify_available() {
  local s; s="$(existing_state)"
  [ "$s" = "AVAILABLE" ]
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "ADB lifecycle AVAILABLE" -- verify_available; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "ADB created but not AVAILABLE"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false adb_provisioned 1
log_event "$SKILL" "$TASK" "$TIER" false ok display_name="$DISPLAY_NAME" -- "Autonomous Database provisioned and AVAILABLE"
exit "$EX_OK"
