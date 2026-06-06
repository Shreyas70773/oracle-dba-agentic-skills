#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Guaranteed restore point management for Oracle 19c & 23ai, EE,
# single_instance / Data Guard.
#
# Subcommands:
#   list                       (T1, OBSERVE) print all restore points. Read-only, runs immediately.
#   create --name NAME         (T2, REVERSIBLE) create GUARANTEE FLASHBACK DATABASE restore point.
#                              Idempotent: existing name -> no-op. --dry-run default.
#   drop   --name NAME         (T2, REVERSIBLE) drop a restore point.
#                              !!! Dropping a GUARANTEED restore point RELEASES its
#                              flashback space and you can NO LONGER flash back to it.
#                              Idempotent: missing name -> no-op. --dry-run default;
#                              additionally requires --confirm-drop on --execute.
#
# In-DB work runs through SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. Creating/dropping guaranteed restore points requires
# the connection's user to hold the needed privilege (SYSBACKUP/SYSDBA-equivalent
# granted to dba_ai_conn out of band, per site policy).
#
# Preconditions for create: database in ARCHIVELOG mode with a configured FRA
# (db_recovery_file_dest). A guaranteed restore point does NOT require FLASHBACK
# DATABASE to be ON, but DOES require ARCHIVELOG + FRA. Verified by precheck.
#
# Usage:
#   restore_point.sh list
#   restore_point.sh create --name BEFORE_PATCH_2026_06 [--execute]
#   restore_point.sh drop   --name BEFORE_PATCH_2026_06 [--confirm-drop] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="backup"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

# ---- subcommand ----
SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|create|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|create|drop)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

RP_NAME=""
CONFIRM_DROP="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)         RP_NAME="${2:?}"; shift 2 ;;
    --confirm-drop) CONFIRM_DROP="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Restore-point names: enforce a sane Oracle identifier (no injection via name).
validate_name() {
  case "$RP_NAME" in
    "") echo "ERROR: --name is required for '$SUBCMD'." >&2
        log_event "$SKILL" "rp-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
        exit "$EX_USAGE" ;;
  esac
  if ! printf '%s' "$RP_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --name '$RP_NAME' is not a valid restore point identifier." >&2
    log_event "$SKILL" "rp-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid restore point name"
    exit "$EX_USAGE"
  fi
}

run_sql_file() {
  # run_sql_file <task> <define-or-empty> <sqlfile>
  # Routed through connect_db (the sanctioned, redacting, secret-guarded helper)
  # rather than re-spawning sqlcl by hand. connect_db opens the wallet-backed
  # saved connection dba_ai_conn and accepts a SQL string (DEFINE + @script).
  local task="$1"; local defn="$2"; local file="$3"
  if [ -n "$defn" ]; then
    connect_db "$SKILL" "$task" "DEFINE $defn
@$file"
  else
    connect_db "$SKILL" "$task" "@$file"
  fi
}

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "list restore points (read-only)"
  if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "rp-list" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl not found"
    exit "$EX_CONNECT"
  fi
  if ! connect_db "$SKILL" "rp-list" "@$SQL_DIR/restore_point_list.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "rp-list" "$TIER" false ok -- "restore point list reported"
  exit "$EX_OK"
fi

# ============================ CREATE / DROP (T2) ===========================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
validate_name

if [ "$SUBCMD" = "create" ]; then
  TASK="rp-create"
  print_banner "$TIER" "REVERSIBLE" "create guaranteed restore point ; --dry-run default ; --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: CREATE RESTORE POINT \"$RP_NAME\" GUARANTEE FLASHBACK DATABASE -----" >&2
    echo "(idempotent: if it already exists, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$RP_NAME" -- "dry-run preview; --execute to create restore point"
    exit "$EX_OK"
  fi

  # Precheck: ARCHIVELOG + FRA configured (guaranteed RP requires both).
  # Routed through connect_db (sanctioned helper); we grep its redacted stdout.
  rp_precheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT log_mode FROM v\$database;
SELECT value FROM v\$parameter WHERE name='db_recovery_file_dest';" \
      | grep -q 'ARCHIVELOG'
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "ARCHIVELOG + FRA configured" -- rp_precheck; then
    exit "$EX_PRECHECK"
  fi

  if ! run_sql_file "$TASK" "RP_NAME=$RP_NAME" "$SQL_DIR/restore_point_create.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$RP_NAME" -- "create restore point failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: the named restore point now exists. Routed through connect_db.
  rp_postcheck_create() {
    connect_db "$SKILL" "$TASK" \
      "SELECT name FROM v\$restore_point WHERE UPPER(name)=UPPER('$RP_NAME');" \
      | grep -qi "$RP_NAME"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "restore point $RP_NAME exists" -- rp_postcheck_create; then
    exit "$EX_POSTCHECK"
  fi

  log_event "$SKILL" "$TASK" "$TIER" false ok name="$RP_NAME" -- "guaranteed restore point ensured"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "drop" ]; then
  TASK="rp-drop"
  print_banner "$TIER" "REVERSIBLE" "DROP restore point (frees flashback space) ; --dry-run default ; --execute to act"

  echo "********************************************************************************" >&2
  echo "WARNING: dropping a GUARANTEED restore point RELEASES the flashback log space it" >&2
  echo "         pins. After the drop you can NO LONGER flash the database back to it." >&2
  echo "         This cannot be undone (you can only create a NEW restore point going" >&2
  echo "         forward). Be sure no recovery plan depends on '$RP_NAME'." >&2
  echo "********************************************************************************" >&2

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: DROP RESTORE POINT \"$RP_NAME\" -----" >&2
    echo "(idempotent: if it does not exist, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$RP_NAME" -- "dry-run preview; --execute (and --confirm-drop) to drop restore point"
    exit "$EX_OK"
  fi

  # Extra confirmation required for the destructive-space drop, even with --execute.
  if [ "$CONFIRM_DROP" != "yes" ]; then
    echo "ERROR: dropping a restore point requires --confirm-drop in addition to --execute." >&2
    log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_USAGE" name="$RP_NAME" -- "drop blocked: --confirm-drop missing"
    exit "$EX_USAGE"
  fi

  if ! run_sql_file "$TASK" "RP_NAME=$RP_NAME" "$SQL_DIR/restore_point_drop.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$RP_NAME" -- "drop restore point failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: the named restore point is gone. Routed through connect_db.
  rp_postcheck_drop() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM v\$restore_point WHERE UPPER(name)=UPPER('$RP_NAME');" \
      | grep -Eq '(^| )0( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "restore point $RP_NAME removed" -- rp_postcheck_drop; then
    exit "$EX_POSTCHECK"
  fi

  log_event "$SKILL" "$TASK" "$TIER" false ok name="$RP_NAME" -- "restore point dropped; flashback space released"
  exit "$EX_OK"
fi
