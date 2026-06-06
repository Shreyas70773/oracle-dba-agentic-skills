#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Restore point management for the flashback family (Oracle 19c & 23ai, EE,
# single_instance / Data Guard). A restore point is a named SCN bookmark:
#   * NORMAL    restore point  -> a lightweight alias for an SCN/time (no space pinned).
#   * GUARANTEED restore point -> GUARANTEE FLASHBACK DATABASE: pins flashback logs so you can
#                                 FLASHBACK DATABASE back to it later (that rewind is itself T3,
#                                 see references/runbooks.md#flashback-database).
#
# Subcommands:
#   list                          (T1, OBSERVE) print all restore points + flashback DB window. Read-only.
#   create --name NAME            (T2, REVERSIBLE) CREATE RESTORE POINT (add --guarantee for a
#          [--guarantee]          guaranteed RP). Idempotent: existing name -> no-op. --dry-run default.
#          [--execute]
#   drop   --name NAME            (T2, REVERSIBLE) DROP RESTORE POINT.
#          [--confirm-drop]       !!! Dropping a GUARANTEED RP RELEASES its pinned flashback space;
#          [--execute]            you can NO LONGER flash the DB back to it. Idempotent: missing
#                                 name -> no-op. Requires --confirm-drop on --execute.
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. A GUARANTEED restore point requires ARCHIVELOG + a configured FRA
# (db_recovery_file_dest); it does NOT require FLASHBACK DATABASE to be ON. Verified by precheck.
#
# Usage:
#   restore_point.sh list
#   restore_point.sh create --name BEFORE_PATCH_2026_06 --guarantee [--execute]
#   restore_point.sh drop   --name BEFORE_PATCH_2026_06 --confirm-drop [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|create|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|create|drop)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
RP_NAME="" GUARANTEE="no" CONFIRM_DROP="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)         RP_NAME="${2:?}"; shift 2 ;;
    --guarantee)    GUARANTEE="yes"; shift ;;
    --confirm-drop) CONFIRM_DROP="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

run_sql_file() {
  local task="$1"; local defn="$2"; local file="$3"
  if [ -n "$defn" ]; then
    connect_db "$SKILL" "$task" "DEFINE $defn
@$file"
  else
    connect_db "$SKILL" "$task" "@$file"
  fi
}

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

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "rp-$SUBCMD" T1 false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "list restore points + flashback DB window (read-only)"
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
  RP_KIND="normal"; [ "$GUARANTEE" = "yes" ] && RP_KIND="GUARANTEED"
  print_banner "$TIER" "REVERSIBLE" "create $RP_KIND restore point ; --dry-run default ; --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    if [ "$GUARANTEE" = "yes" ]; then
      echo "----- [dry-run] would run: CREATE RESTORE POINT \"$RP_NAME\" GUARANTEE FLASHBACK DATABASE -----" >&2
    else
      echo "----- [dry-run] would run: CREATE RESTORE POINT \"$RP_NAME\" -----" >&2
    fi
    echo "(idempotent: if it already exists, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$RP_NAME" guarantee="$GUARANTEE" -- "dry-run preview; --execute to create restore point"
    exit "$EX_OK"
  fi

  # GUARANTEED RP requires ARCHIVELOG + a configured FRA; a normal RP only needs the DB open.
  # A single DB round-trip emits two machine-readable markers; BOTH must hold. Note we match
  # ' ARCHIVELOG' (leading space) so NOARCHIVELOG does NOT satisfy the ARCHIVELOG check.
  if [ "$GUARANTEE" = "yes" ]; then
    rp_precheck() {
      local out
      out="$(connect_db "$SKILL" "$TASK" \
        "SET HEADING OFF FEEDBACK OFF
SELECT 'KEYVAL log_mode=' || log_mode FROM v\$database;
SELECT 'KEYVAL fra_dest=' || NVL(value,'NONE') FROM v\$parameter WHERE name='db_recovery_file_dest';")" || return 1
      # ARCHIVELOG (but not NOARCHIVELOG) AND a non-empty FRA destination.
      printf '%s' "$out" | grep -Eq 'KEYVAL log_mode=ARCHIVELOG' \
        && ! printf '%s' "$out" | grep -Eq 'KEYVAL log_mode=NOARCHIVELOG' \
        && printf '%s' "$out" | grep -Eq 'KEYVAL fra_dest=.*[^ ]' \
        && ! printf '%s' "$out" | grep -Eq 'KEYVAL fra_dest=NONE *$'
    }
    if ! precheck "$SKILL" "$TASK" "$TIER" "ARCHIVELOG + FRA configured (guaranteed RP)" -- rp_precheck; then
      echo "ERROR: a GUARANTEED restore point needs ARCHIVELOG mode AND a configured FRA (db_recovery_file_dest)." >&2
      exit "$EX_PRECHECK"
    fi
  fi

  if ! run_sql_file "$TASK" "RP_NAME=$RP_NAME RP_GUARANTEE=$GUARANTEE" "$SQL_DIR/restore_point_create.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$RP_NAME" -- "create restore point failed"
    exit "$EX_GENERAL"
  fi

  rp_postcheck_create() {
    connect_db "$SKILL" "$TASK" \
      "SELECT name FROM v\$restore_point WHERE UPPER(name)=UPPER('$RP_NAME');" \
      | grep -qi "$RP_NAME"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "restore point $RP_NAME exists" -- rp_postcheck_create; then
    exit "$EX_POSTCHECK"
  fi

  log_event "$SKILL" "$TASK" "$TIER" false ok name="$RP_NAME" guarantee="$GUARANTEE" -- "restore point ensured"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "drop" ]; then
  TASK="rp-drop"
  print_banner "$TIER" "REVERSIBLE" "DROP restore point (frees flashback space) ; --dry-run default ; --execute to act"

  echo "********************************************************************************" >&2
  echo "WARNING: dropping a GUARANTEED restore point RELEASES the flashback log space it" >&2
  echo "         pins. After the drop you can NO LONGER flash the database back to it." >&2
  echo "         Be sure no recovery plan depends on '$RP_NAME'." >&2
  echo "********************************************************************************" >&2

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: DROP RESTORE POINT \"$RP_NAME\" -----" >&2
    echo "(idempotent: if it does not exist, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$RP_NAME" -- "dry-run preview; --execute (and --confirm-drop) to drop restore point"
    exit "$EX_OK"
  fi

  if [ "$CONFIRM_DROP" != "yes" ]; then
    echo "ERROR: dropping a restore point requires --confirm-drop in addition to --execute." >&2
    log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_USAGE" name="$RP_NAME" -- "drop blocked: --confirm-drop missing"
    exit "$EX_USAGE"
  fi

  if ! run_sql_file "$TASK" "RP_NAME=$RP_NAME" "$SQL_DIR/restore_point_drop.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$RP_NAME" -- "drop restore point failed"
    exit "$EX_GENERAL"
  fi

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
