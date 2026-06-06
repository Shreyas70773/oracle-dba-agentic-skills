#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# provision_base_db.sh - Provision an OCI Base Database Service DB system (VM shape) via
# the OCI CLI. Reversible (the DB system can be terminated), low blast-radius (a NEW
# resource only), dry-run by default, fully logged, with an OCI control-plane postcheck.
#
#   --dry-run (DEFAULT) print the exact `oci db system launch` plan; change nothing.
#   --execute           launch the DB system (idempotent: NO-OP if a DB system with the
#                       same --display-name already exists non-TERMINATED in the
#                       compartment), then wait for AVAILABLE and postcheck the state.
#
# IDEMPOTENT: before launching, lists DB systems in the compartment and matches
# --display-name. A non-TERMINATED match -> outcome=noop, exit 0 (no second launch).
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_OCI_BIN              oci CLI binary (default 'oci')
#   ODB_COMPARTMENT_OCID     target compartment OCID (required; or --compartment-ocid)
#   ODB_BDB_DISPLAY_NAME     DB system display name (required; or --display-name)
#   ODB_BDB_DBNAME           database name (required; or --db-name)
#   ODB_BDB_AD               availability domain (required; or --availability-domain)
#   ODB_BDB_SUBNET_OCID      subnet OCID (required; or --subnet-ocid)
#   ODB_BDB_SHAPE            DB system shape (default VM.Standard2.2; or --shape)
#   ODB_BDB_CPU_CORES        CPU core count (default 2; or --cpu-core-count)
#   ODB_BDB_EDITION          ENTERPRISE_EDITION|ENTERPRISE_EDITION_HIGH_PERFORMANCE|... (default ENTERPRISE_EDITION)
#   ODB_BDB_DBVERSION        e.g. 19.0.0.0 | 23.0.0.0 (default 19.0.0.0; or --db-version)
#   ODB_BDB_STORAGE_GB       initial data storage GB (default 256)
#   ODB_BDB_LICENSE          LICENSE_INCLUDED|BRING_YOUR_OWN_LICENSE (default BRING_YOUR_OWN_LICENSE)
#   ODB_BDB_HOSTNAME         host name prefix (required; or --hostname)
#
# SECRETS: the SYS/admin password is NEVER passed on argv/env/file. The OCI CLI reads it
# from an OCI Vault secret reference: set ODB_BDB_PASSWORD_SECRET_OCID to a Vault secret
# OCID; the script passes it as --admin-password-secret-id (wallet/Vault-resolved). SSH
# public key is supplied via ODB_BDB_SSH_PUBKEY_FILE (a path to a *.pub file - public key
# only, never a private key). If the password secret is unset in --execute mode the script
# STOPS with EX_SECRET (8).
#
# Runs against OCI Base DB for both 19c and 23ai. Behaviour-equivalent to .ps1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="cloud-oci"
TASK="provision-base-db"
TIER="T2"

OCI_BIN="${ODB_OCI_BIN:-oci}"
COMPARTMENT="${ODB_COMPARTMENT_OCID:-}"
DISPLAY_NAME="${ODB_BDB_DISPLAY_NAME:-}"
DB_NAME="${ODB_BDB_DBNAME:-}"
AD="${ODB_BDB_AD:-}"
SUBNET="${ODB_BDB_SUBNET_OCID:-}"
SHAPE="${ODB_BDB_SHAPE:-VM.Standard2.2}"
CPU_CORES="${ODB_BDB_CPU_CORES:-2}"
EDITION="${ODB_BDB_EDITION:-ENTERPRISE_EDITION}"
DBVERSION="${ODB_BDB_DBVERSION:-19.0.0.0}"
STORAGE_GB="${ODB_BDB_STORAGE_GB:-256}"
LICENSE="${ODB_BDB_LICENSE:-BRING_YOUR_OWN_LICENSE}"
HOSTNAME_PREFIX="${ODB_BDB_HOSTNAME:-}"
PW_SECRET="${ODB_BDB_PASSWORD_SECRET_OCID:-}"
SSH_PUBKEY_FILE="${ODB_BDB_SSH_PUBKEY_FILE:-}"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--compartment-ocid OCID] [--display-name NAME]
          [--db-name NAME] [--availability-domain AD] [--subnet-ocid OCID]
          [--shape SHAPE] [--cpu-core-count N] [--edition EDITION]
          [--db-version VER] [--storage-gb N] [--hostname PREFIX]
  --dry-run (DEFAULT) print the launch plan; change nothing.
  --execute           launch the DB system if it does not already exist (idempotent by display-name).
Secrets: SYS/admin password comes from an OCI Vault secret (ODB_BDB_PASSWORD_SECRET_OCID),
SSH public key from ODB_BDB_SSH_PUBKEY_FILE (*.pub only). Never plaintext on argv/env/file.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --compartment-ocid)    COMPARTMENT="${2:?}"; shift 2 ;;
    --display-name)        DISPLAY_NAME="${2:?}"; shift 2 ;;
    --db-name)             DB_NAME="${2:?}"; shift 2 ;;
    --availability-domain) AD="${2:?}"; shift 2 ;;
    --subnet-ocid)         SUBNET="${2:?}"; shift 2 ;;
    --shape)               SHAPE="${2:?}"; shift 2 ;;
    --cpu-core-count)      CPU_CORES="${2:?}"; shift 2 ;;
    --edition)             EDITION="${2:?}"; shift 2 ;;
    --db-version)          DBVERSION="${2:?}"; shift 2 ;;
    --storage-gb)          STORAGE_GB="${2:?}"; shift 2 ;;
    --hostname)            HOSTNAME_PREFIX="${2:?}"; shift 2 ;;
    --dry-run|--execute)   shift ;;
    --help|-h)             usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "OCI Base Database provisioning ; --dry-run default, --execute to act"
require_dry_run "$@"

# Refuse plaintext secrets in the meaningful inputs.
if ! _odb_assert_no_plaintext_secret "$COMPARTMENT" "$DISPLAY_NAME" "$DB_NAME" "$SUBNET" "$PW_SECRET"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-credential pattern in an argument"
  exit "$EX_SECRET"
fi

# Required inputs.
for pair in "compartment:$COMPARTMENT" "display-name:$DISPLAY_NAME" "db-name:$DB_NAME" \
            "availability-domain:$AD" "subnet-ocid:$SUBNET" "hostname:$HOSTNAME_PREFIX"; do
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

# --- Idempotency probe: does a DB system with this display-name already exist? ----
existing_state() {
  "$OCI_BIN" db system list \
    --compartment-id "$COMPARTMENT" \
    --display-name "$DISPLAY_NAME" \
    --query "data[?\"lifecycle-state\"!='TERMINATED'] | [0].\"lifecycle-state\"" \
    --raw-output 2>/dev/null || true
}

set +e
STATE="$(existing_state)"
set -e
if [ -n "$STATE" ] && [ "$STATE" != "null" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop existing_state="$STATE" display_name="$DISPLAY_NAME" -- "DB system already exists; idempotent no-op"
  echo "[noop] DB system '$DISPLAY_NAME' already exists (state=$STATE). Nothing to do." >&2
  exit "$EX_OK"
fi

# Build the launch argument array.
build_launch_args() {
  LAUNCH_ARGS=(
    db system launch
    --compartment-id "$COMPARTMENT"
    --display-name "$DISPLAY_NAME"
    --availability-domain "$AD"
    --subnet-id "$SUBNET"
    --shape "$SHAPE"
    --hostname "$HOSTNAME_PREFIX"
    --cpu-core-count "$CPU_CORES"
    --database-edition "$EDITION"
    --db-name "$DB_NAME"
    --db-version "$DBVERSION"
    --initial-data-storage-size-in-gb "$STORAGE_GB"
    --license-model "$LICENSE"
    --node-count 1
    --wait-for-state AVAILABLE
  )
  # SSH public key (public only). The CLI takes a list of authorized keys.
  if [ -n "$SSH_PUBKEY_FILE" ] && [ -f "$SSH_PUBKEY_FILE" ]; then
    LAUNCH_ARGS+=( --ssh-authorized-keys-file "$SSH_PUBKEY_FILE" )
  fi
  # Admin password resolved from an OCI Vault secret (never a literal).
  if [ -n "$PW_SECRET" ]; then
    LAUNCH_ARGS+=( --admin-password-secret-id "$PW_SECRET" )
  fi
}
build_launch_args

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] Would run (admin password resolved from OCI Vault secret, never shown):" >&2
  printf '  %s' "$OCI_BIN" >&2
  for a in "${LAUNCH_ARGS[@]}"; do printf ' %q' "$a" >&2; done
  printf '\n' >&2
  if [ -z "$PW_SECRET" ]; then
    echo "[dry-run] NOTE: ODB_BDB_PASSWORD_SECRET_OCID is unset; --execute will STOP (EX_SECRET) until a wallet/Vault secret is provided." >&2
  fi
  if [ -z "$SSH_PUBKEY_FILE" ]; then
    echo "[dry-run] NOTE: ODB_BDB_SSH_PUBKEY_FILE is unset; supply a *.pub file path so the launch includes an SSH key." >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop display_name="$DISPLAY_NAME" shape="$SHAPE" cores="$CPU_CORES" edition="$EDITION" db_version="$DBVERSION" -- "dry-run: printed DB system launch plan; changed nothing"
  exit "$EX_OK"
fi

# --- Execute path ------------------------------------------------------------
if [ -z "$PW_SECRET" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refusing to launch DB system without a wallet/Vault SYS-password secret (set ODB_BDB_PASSWORD_SECRET_OCID)"
  exit "$EX_SECRET"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok display_name="$DISPLAY_NAME" shape="$SHAPE" cores="$CPU_CORES" -- "launching Base Database DB system (waiting for AVAILABLE)"

set +e
OUT="$("$OCI_BIN" "${LAUNCH_ARGS[@]}" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$rc" -- "DB system launch failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the new DB system is present and AVAILABLE.
verify_available() {
  local s; s="$(existing_state)"
  [ "$s" = "AVAILABLE" ]
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "DB system lifecycle AVAILABLE" -- verify_available; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "DB system launched but not AVAILABLE"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false base_db_provisioned 1
log_event "$SKILL" "$TASK" "$TIER" false ok display_name="$DISPLAY_NAME" -- "Base Database DB system provisioned and AVAILABLE"
exit "$EX_OK"
