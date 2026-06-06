#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# configure_cloud_backup.sh - Configure managed cloud backup for an OCI database.
# Reversible (a retention/destination setting can be changed back), low blast-radius
# (no data destroyed), dry-run by default, fully logged, with a control-plane postcheck.
#
# Supports two targets via --target:
#   adb       Autonomous Database: set automatic-backup retention (days) via
#             `oci db autonomous-database update --backup-retention-period-in-days`.
#   base-db   Base Database (managed automatic backups): set the database's
#             auto-backup window/retention via `oci db database update` with a
#             db-backup-config JSON (autoBackupEnabled + recoveryWindowInDays).
#
# IDEMPOTENT: reads the current retention/config first. If it already matches the desired
#   value, logs outcome=noop and exits 0 (no update issued). CONFIGURE-style declarative.
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_OCI_BIN            oci CLI binary (default 'oci')
#   ODB_ADB_OCID           Autonomous DB OCID (for --target adb; or --adb-ocid)
#   ODB_BDB_DATABASE_OCID  Base DB database OCID (for --target base-db; or --database-ocid)
#   ODB_BACKUP_RETENTION   desired retention in days (default 30; or --retention-days)
#
# SECRETS: none. OCI auth = the host OCI CLI config / instance principal already
#   configured (~/.oci/config or OCI_CLI_AUTH=instance_principal); never passed here.
#   This is the CLOUD-managed backup config (RMAN/scheduled-backup wrappers for on-prem
#   live in the backup-and-recovery skill).
#
# Runs against OCI for both 19c and 23ai databases. Behaviour-equivalent to .ps1.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="cloud-oci"
TASK="configure-cloud-backup"
TIER="T2"

OCI_BIN="${ODB_OCI_BIN:-oci}"
TARGET=""
ADB_OCID="${ODB_ADB_OCID:-}"
DB_OCID="${ODB_BDB_DATABASE_OCID:-}"
RETENTION="${ODB_BACKUP_RETENTION:-30}"

usage() {
  cat >&2 <<EOF
Usage: $0 --target adb|base-db [--dry-run|--execute] [--retention-days N]
          [--adb-ocid OCID] [--database-ocid OCID]
  --target adb       configure Autonomous DB automatic-backup retention.
  --target base-db   configure Base DB managed auto-backup window/retention.
  --retention-days N desired retention in days (default $RETENTION).
  --dry-run (DEFAULT) print the update plan; change nothing.
  --execute           apply the retention change if it differs from current (idempotent).
Secrets: none. OCI auth comes from the host OCI CLI config / instance principal.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --target)         TARGET="${2:?}"; shift 2 ;;
    --retention-days) RETENTION="${2:?}"; shift 2 ;;
    --adb-ocid)       ADB_OCID="${2:?}"; shift 2 ;;
    --database-ocid)  DB_OCID="${2:?}"; shift 2 ;;
    --dry-run|--execute) shift ;;
    --help|-h)        usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" REVERSIBLE "OCI cloud backup configuration ; --dry-run default, --execute to act"
require_dry_run "$@"

if ! _odb_assert_no_plaintext_secret "$ADB_OCID" "$DB_OCID"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext-credential pattern in an argument"
  exit "$EX_SECRET"
fi

case "$TARGET" in
  adb)
    [ -n "$ADB_OCID" ] || { log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--target adb requires --adb-ocid (or ODB_ADB_OCID)"; usage; exit "$EX_USAGE"; } ;;
  base-db)
    [ -n "$DB_OCID" ] || { log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--target base-db requires --database-ocid (or ODB_BDB_DATABASE_OCID)"; usage; exit "$EX_USAGE"; } ;;
  *)
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--target must be adb|base-db"; usage; exit "$EX_USAGE" ;;
esac

case "$RETENTION" in
  ''|*[!0-9]*) log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "--retention-days must be a positive integer"; exit "$EX_USAGE" ;;
esac

if ! command -v "$OCI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "OCI CLI '$OCI_BIN' not found"
  exit "$EX_CONNECT"
fi

# --- Read current retention (idempotency probe) ------------------------------
current_retention() {
  if [ "$TARGET" = "adb" ]; then
    "$OCI_BIN" db autonomous-database get --autonomous-database-id "$ADB_OCID" \
      --query 'data."backup-retention-period-in-days"' --raw-output 2>/dev/null || true
  else
    "$OCI_BIN" db database get --database-id "$DB_OCID" \
      --query 'data."db-backup-config"."recovery-window-in-days"' --raw-output 2>/dev/null || true
  fi
}

set +e
CUR="$(current_retention)"
set -e

if [ -n "$CUR" ] && [ "$CUR" = "$RETENTION" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$TARGET" retention_days="$RETENTION" -- "retention already $RETENTION days; idempotent no-op"
  echo "[noop] $TARGET backup retention already $RETENTION days. Nothing to do." >&2
  exit "$EX_OK"
fi

# Build the update argument array.
build_update_args() {
  if [ "$TARGET" = "adb" ]; then
    UPDATE_ARGS=(
      db autonomous-database update
      --autonomous-database-id "$ADB_OCID"
      --backup-retention-period-in-days "$RETENTION"
      --force
      --wait-for-state AVAILABLE
    )
  else
    # Base DB: managed auto-backup config JSON (autoBackup enabled + recovery window).
    local cfg
    cfg="$(printf '{"autoBackupEnabled": true, "recoveryWindowInDays": %s}' "$RETENTION")"
    UPDATE_ARGS=(
      db database update
      --database-id "$DB_OCID"
      --db-backup-config "$cfg"
      --force
      --wait-for-state AVAILABLE
    )
  fi
}
build_update_args

if [ "$ODB_DRY_RUN" = "true" ]; then
  echo "[dry-run] current retention: ${CUR:-<unknown>} days -> desired: $RETENTION days" >&2
  echo "[dry-run] Would run:" >&2
  printf '  %s' "$OCI_BIN" >&2
  for a in "${UPDATE_ARGS[@]}"; do printf ' %q' "$a" >&2; done
  printf '\n' >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop target="$TARGET" current="${CUR:-unknown}" desired="$RETENTION" -- "dry-run: printed backup-config update plan; changed nothing"
  exit "$EX_OK"
fi

# --- Execute path ------------------------------------------------------------
log_event "$SKILL" "$TASK" "$TIER" false ok target="$TARGET" current="${CUR:-unknown}" desired="$RETENTION" -- "updating cloud backup retention"

set +e
OUT="$("$OCI_BIN" "${UPDATE_ARGS[@]}" 2>&1)"
rc=$?
set -e
printf '%s\n' "$OUT" | _odb_redact

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$rc" -- "backup-config update failed"
  exit "$EX_GENERAL"
fi

# Postcheck: retention now equals desired.
verify_retention() {
  local s; s="$(current_retention)"
  [ "$s" = "$RETENTION" ]
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "retention now $RETENTION days" -- verify_retention; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "update ran but retention not $RETENTION"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false backup_retention_days "$RETENTION"
log_event "$SKILL" "$TASK" "$TIER" false ok target="$TARGET" retention_days="$RETENTION" -- "cloud backup retention configured"
exit "$EX_OK"
