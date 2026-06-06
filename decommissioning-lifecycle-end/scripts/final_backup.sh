#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Final backup before decommission (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does:
#   * Takes a TAGGED, KEEP (archival) whole-database RMAN backup + archived logs +
#     controlfile/spfile autobackup, so a retired database can still be restored
#     for the legal/retention window. The KEEP UNTIL/FOREVER policy exempts this
#     backup set from the normal retention prune.
#   * Idempotent: if a COMPLETED backup carrying the same decommission tag already
#     exists within --window-hours -> no-op (exit 0). Re-runnable safely.
#   * Dry-run is DEFAULT: prints the exact RMAN script + connection plan, runs
#     nothing. Pass --execute to actually take the backup.
#
# WHY T2 (not T3): a backup is purely ADDITIVE — it only writes new backup pieces,
# it never mutates or removes live data. Nothing here is destructive, so it is
# reversible/low-blast-radius and may self-execute with --execute. (The DESTRUCTION
# this protects — shutdown/drop/wipe — is T3 and lives in references/runbooks.md.)
#
# Credentials: RMAN connects with OS/wallet auth only. --target defaults to '/'
#   (local OS auth) or an @wallet_alias. A recovery catalog (optional) is referenced
#   by a wallet alias via --catalog. NEVER pass user/password on argv.
#
# Usage:
#   final_backup.sh --tag DECOMM_<DB> [options] --execute
#
# Options:
#   --tag TAG            RMAN tag stamped on the backup (default DECOMM_<datestamp>)
#   --keep-until DATE    KEEP UNTIL TIME 'YYYY-MM-DD' (legal/retention horizon).
#                        Omit -> KEEP FOREVER (requires a recovery catalog).
#   --target ALIAS       RMAN target: '/' (default, OS auth) or '@wallet_alias'
#   --catalog ALIAS      recovery catalog wallet alias (required for KEEP FOREVER)
#   --device disk|sbt    backup device (default disk)
#   --window-hours N     idempotency window for the dup-check (default 24)
#   --compress           use AS COMPRESSED BACKUPSET (Basic compression; license-safe)
#   --execute            actually run (otherwise dry-run preview only)
#   --dry-run            force preview (default)
#   -h | --help
#
# Exit codes (see _common conventions): 0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="decommission"
TASK="final-backup"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "final pre-decommission backup ; --dry-run default ; --execute to act"

usage() { sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

# ---- defaults ----
DATESTAMP="$(date -u +%Y%m%d)"
TAG=""
KEEP_UNTIL=""
RMAN_TARGET="/"
RMAN_CATALOG=""
DEVICE="disk"
WINDOW_HOURS="24"
COMPRESS="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag)          TAG="${2:?}"; shift 2 ;;
    --keep-until)   KEEP_UNTIL="${2:?}"; shift 2 ;;
    --target)       RMAN_TARGET="${2:?}"; shift 2 ;;
    --catalog)      RMAN_CATALOG="${2:?}"; shift 2 ;;
    --device)       DEVICE="${2:?}"; shift 2 ;;
    --window-hours) WINDOW_HOURS="${2:?}"; shift 2 ;;
    --compress)     COMPRESS="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

[ -z "$TAG" ] && TAG="DECOMM_${DATESTAMP}"

# ---- secret guards: target/catalog must be wallet/OS auth, never user/pass ----
for v in "$RMAN_TARGET" "$RMAN_CATALOG"; do
  case "$v" in
    */*@*|*password=*|*PASSWORD=*)
      echo "ERROR: RMAN target/catalog must be OS auth ('/') or a wallet @alias — never user/pass." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext RMAN connect rejected"
      exit "$EX_SECRET" ;;
  esac
done

case "$DEVICE" in disk|sbt) : ;; *)
  echo "ERROR: --device must be disk|sbt." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad device '$DEVICE'"; exit "$EX_USAGE" ;;
esac

# KEEP FOREVER needs a recovery catalog (it cannot rely on the controlfile).
if [ -z "$KEEP_UNTIL" ] && [ -z "$RMAN_CATALOG" ]; then
  echo "ERROR: KEEP FOREVER (no --keep-until) requires a recovery catalog (--catalog <alias>)." >&2
  echo "       Either supply --keep-until 'YYYY-MM-DD' or --catalog <wallet-alias>." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "KEEP FOREVER without catalog"
  exit "$EX_USAGE"
fi

# ---- build the KEEP clause + device/compression ----
if [ -n "$KEEP_UNTIL" ]; then
  KEEP_CLAUSE="KEEP UNTIL TIME \"TO_DATE('${KEEP_UNTIL}','YYYY-MM-DD')\""
else
  KEEP_CLAUSE="KEEP FOREVER"
fi
if [ "$DEVICE" = "sbt" ]; then
  ALLOC="ALLOCATE CHANNEL c1 DEVICE TYPE sbt;"
else
  ALLOC="ALLOCATE CHANNEL c1 DEVICE TYPE disk;"
fi
BSET="BACKUPSET"
[ "$COMPRESS" = "yes" ] && BSET="COMPRESSED BACKUPSET"

# RMAN connect string (OS/wallet only).
RMAN_CONNECT="TARGET ${RMAN_TARGET}"
[ -n "$RMAN_CATALOG" ] && RMAN_CONNECT="$RMAN_CONNECT CATALOG ${RMAN_CATALOG}"

# RMAN command script (heredoc rendered at run/preview time).
read -r -d '' RMAN_SCRIPT <<EOF || true
RUN {
  $ALLOC
  BACKUP AS $BSET $KEEP_CLAUSE TAG '$TAG'
    DATABASE PLUS ARCHIVELOG;
  RELEASE CHANNEL c1;
}
LIST BACKUP SUMMARY TAG '$TAG';
EOF

# ---- idempotency: does a COMPLETED backup with this TAG already exist in window? ----
already_done="no"
DUP_SQL="SELECT COUNT(*) AS n FROM v\$rman_backup_job_details j
WHERE j.status='COMPLETED' AND j.input_type IN ('DB FULL','DB INCR')
  AND j.end_time > SYSDATE - ($WINDOW_HOURS/24)
  AND EXISTS (SELECT 1 FROM v\$backup_piece bp WHERE bp.tag=UPPER('$TAG'));"
set +e
DUP_OUT="$(connect_db "$SKILL" "$TASK" "$DUP_SQL" 2>/dev/null)"
set -e
if printf '%s\n' "$DUP_OUT" | grep -Eq '(^| )[1-9][0-9]*( |$)'; then
  already_done="yes"
fi

if [ "$already_done" = "yes" ]; then
  echo "[noop] A COMPLETED final backup tagged '$TAG' already exists within ${WINDOW_HOURS}h." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop tag="$TAG" window_hours="$WINDOW_HOURS" -- "final backup already present; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] RMAN connect -----" >&2
  echo "rman $RMAN_CONNECT" >&2
  echo "----- [dry-run] RMAN script that WOULD run -----" >&2
  printf '%s\n' "$RMAN_SCRIPT" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop tag="$TAG" device="$DEVICE" keep="${KEEP_UNTIL:-FOREVER}" -- "dry-run preview; --execute to take final backup"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck: instance reachable + ARCHIVELOG mode (KEEP/archival backup needs it).
fb_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT 1 FROM v\$database WHERE log_mode='ARCHIVELOG';"
}
if ! precheck "$SKILL" "$TASK" "$TIER" "instance reachable + ARCHIVELOG mode" -- fb_precheck; then
  exit "$EX_PRECHECK"
fi

if ! command -v rman >/dev/null 2>&1; then
  echo "ERROR: rman not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "rman binary missing"
  exit "$EX_GENERAL"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok tag="$TAG" device="$DEVICE" keep="${KEEP_UNTIL:-FOREVER}" -- "starting final pre-decommission backup"

set +e
RMAN_OUT="$(printf '%s\n%s\nEXIT;\n' "CONNECT $RMAN_CONNECT" "$RMAN_SCRIPT" | rman 2>&1)"
RMAN_RC=$?
set -e
printf '%s\n' "$RMAN_OUT" | _odb_redact >&2

if [ "$RMAN_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$RMAN_RC" tag="$TAG" -- "rman final backup failed"
  exit "$EX_GENERAL"
fi

# Postcheck: a COMPLETED DB backup exists within the window (final_backup_verify.sql).
fb_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "DEFINE MAX_AGE_HOURS=$WINDOW_HOURS
@$SQL_DIR/final_backup_verify.sql"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "verified COMPLETED final backup within ${WINDOW_HOURS}h" -- fb_postcheck; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" tag="$TAG" -- "final backup postcheck failed"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false final_backup_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok tag="$TAG" -- "final pre-decommission backup completed and verified"
exit "$EX_OK"
