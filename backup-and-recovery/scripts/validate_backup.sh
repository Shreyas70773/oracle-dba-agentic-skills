#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | non-destructive backup validation ; --dry-run preview (default) ; --execute to run
#
# Backup validation (L2). Runs RMAN RESTORE ... VALIDATE and/or VALIDATE BACKUPSET.
# These read backups and verify they are restorable / not corrupt; they make NO
# changes to the database or to the backups (nothing is actually restored). They
# are classified T2 here because they are I/O-intensive and resource-consuming, so
# they follow the dry-run-default contract: with no flags the script PRINTS the
# exact RMAN it would run and changes/scans nothing; --execute performs the scan.
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent: validation has no side effects; re-running just re-validates.
#
# Usage:
#   validate_backup.sh [--mode database|spfile|controlfile|backupset]
#                      [--check-logical] [--tag TAG] [--execute] [--dry-run] [--help]
#
# Secrets: RMAN connects to the target via the wallet-backed saved connection only
# (rman_target_connect helper); never pass user/pass. SYS not used (validate needs
# only SYSBACKUP/DBA-role via the saved connection).
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SKILL="backup"
TASK="validate-backup-l2"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

MODE="database"
CHECK_LOGICAL=0
TAG=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--mode database|spfile|controlfile|backupset] [--check-logical]
                        [--tag TAG] [--execute] [--dry-run]
  --mode M          What to validate (default: database).
                      database     -> RESTORE DATABASE VALIDATE
                      spfile       -> RESTORE SPFILE VALIDATE
                      controlfile  -> RESTORE CONTROLFILE VALIDATE
                      backupset    -> VALIDATE BACKUPSET (all available backupsets) / VALIDATE BACKUP
  --check-logical   Add CHECK LOGICAL (also scans for logical block corruption).
  --tag TAG         Restrict backupset validation to backups with this RMAN tag.
  --execute         Actually run the validation (default is dry-run preview only).
  --dry-run         Force preview mode (default).
NON-DESTRUCTIVE: nothing is restored or changed. Uses wallet-backed RMAN connection only.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode)          MODE="${2:?value required}"; shift 2 ;;
    --check-logical) CHECK_LOGICAL=1; shift ;;
    --tag)           TAG="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run below
    --help|-h)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$MODE" in
  database|spfile|controlfile|backupset) : ;;
  *) echo "ERROR: invalid --mode: $MODE" >&2; usage; exit "$EX_USAGE" ;;
esac

print_banner "$TIER" REVERSIBLE "non-destructive validation; --execute to run"
require_dry_run "$@"

# Reject plaintext secrets in any passed value (defence in depth; helpers also check).
case "${TAG}" in
  */*@*|*password=*|*PASSWORD=*) echo "ERROR: secret-like --tag rejected" >&2; exit "$EX_SECRET" ;;
esac

CHK=""
[ "$CHECK_LOGICAL" -eq 1 ] && CHK=" CHECK LOGICAL"

# Build the RMAN command for the chosen mode. RESTORE ... VALIDATE never writes
# files; VALIDATE BACKUPSET reads and checksums the pieces.
case "$MODE" in
  database)    RMAN_CMD="RESTORE DATABASE VALIDATE${CHK};" ;;
  spfile)      RMAN_CMD="RESTORE SPFILE VALIDATE;" ;;
  controlfile) RMAN_CMD="RESTORE CONTROLFILE VALIDATE;" ;;
  backupset)
    if [ -n "$TAG" ]; then
      RMAN_CMD="VALIDATE${CHK} BACKUPSET TAG '${TAG}';"
    else
      RMAN_CMD="VALIDATE${CHK} BACKUP;"   # validate all available backups
    fi
    ;;
esac

RMAN_SCRIPT="RUN { ${RMAN_CMD} }"

# rman_target_connect: open RMAN against the target using ONLY the wallet-backed
# saved connection. We never embed credentials. If a project provides a saved RMAN
# target alias, honour ODB_RMAN_TARGET (an alias, NOT a credential); default is to
# connect to the locally-set ORACLE_SID via OS authentication ('/').
rman_run() {
  local script="$1"
  if ! command -v rman >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "rman binary not found"
    return "$EX_CONNECT"
  fi
  # ODB_RMAN_TARGET must be an alias/connect identifier resolved by the wallet,
  # never a 'user/pass' string. Default '/' = OS auth, no secret on argv.
  local target="${ODB_RMAN_TARGET:-/}"
  case "$target" in
    */*@*|*password=*)
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "refused plaintext RMAN target"
      return "$EX_SECRET" ;;
  esac
  local out rc
  set +e
  out="$(printf '%s\nEXIT;\n' "$script" | rman target "$target" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

# Precheck: target instance reachable (read-only probe via dba_ai_conn).
# connect_db is a sourced function; pass it directly (precheck runs it in-process).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  cat >&2 <<EOF
[dry-run] Would run RMAN validation (non-destructive, no restore):
  rman target <wallet-resolved alias or '/'>
  ${RMAN_SCRIPT}
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop mode="$MODE" check_logical="$CHECK_LOGICAL" -- "preview only; pass --execute to validate"
  exit "$EX_OK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" check_logical="$CHECK_LOGICAL" -- "starting RMAN ${RMAN_SCRIPT}"

set +e
VAL_OUT="$(rman_run "$RMAN_SCRIPT")"
rc=$?
set -e
printf '%s\n' "$VAL_OUT"

if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" mode="$MODE" -- "RMAN validation reported errors"
  exit "$rc"
fi

# Detect validation failures even when rman exit code is 0 (RMAN can print
# "validation failed" / corruption while still exiting 0 in some paths).
if printf '%s\n' "$VAL_OUT" | grep -Eiq 'validation failed|corrupt|ORA-19[0-9]{3}'; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" mode="$MODE" -- "validation output indicates corruption/failure"
  exit "$EX_POSTCHECK"
fi

# Postcheck: verify there are no NEW corrupt blocks recorded by this validation.
# V$DATABASE_BLOCK_CORRUPTION is populated by VALIDATE; empty == clean (count 0).
set +e
CORR_OUT="$(connect_db "$SKILL" "$TASK" "SELECT COUNT(*) AS c FROM v\$database_block_corruption;")"
set -e
if printf '%s\n' "$CORR_OUT" | grep -Eq '(^| )0( |$)'; then
  log_event "$SKILL" "$TASK" "$TIER" false ok check="no recorded block corruption" -- "postcheck passed"
else
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "block corruption recorded after validate"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false validate_mode_ok 1
log_event "$SKILL" "$TASK" "$TIER" false ok mode="$MODE" -- "backup validation completed clean"
exit "$EX_OK"
