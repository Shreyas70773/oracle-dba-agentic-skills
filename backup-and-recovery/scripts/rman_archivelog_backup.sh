#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_archivelog_backup.sh - Scheduled RMAN ARCHIVED REDO LOG backup, plus
# (optional) input-log reclaim AFTER the log is safely backed up. Sources the
# oracle-dba-common helpers; never reinvents connect/log/guard logic.
#
#   --dry-run (DEFAULT) connect + VALIDATE plan; back up/delete nothing.
#   --execute           precheck -> RMAN archivelog backup -> postcheck.
#   --delete-input      after backup, DELETE archived logs already BACKED UP
#                       (honours CONFIGURE ARCHIVELOG DELETION POLICY). Only
#                       takes effect under --execute.
#   --standby           Data Guard offload to the physical standby.
#   Idempotent: if there are no not-backed-up archivelogs, exits noop.
#
# Secrets: wallet-backed RMAN connect identifier only.
# 19c & 23ai EE: identical syntax.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="backup"
TASK="archivelog-backup"
TIER="T2"
RMAN_TEMPLATE="$SCRIPT_DIR/../rman/arch.rman"

ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
ODB_RMAN_TARGET="${ODB_RMAN_TARGET:-/}"
ODB_RMAN_CATALOG="${ODB_RMAN_CATALOG:-}"
USE_STANDBY="false"
DELETE_INPUT="NO"

print_banner "$TIER" "REVERSIBLE" "RMAN ARCHIVELOG backup ; --dry-run default, --execute to act"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--delete-input] [--standby]
  --delete-input  delete archived logs already backed up (deletion policy honoured); --execute only
  --standby       Data Guard offload to physical standby
EOF
}

for a in "$@"; do
  case "$a" in
    --delete-input) DELETE_INPUT="YES" ;;
    --standby)      USE_STANDBY="true" ;;
    -h|--help)      usage; exit "$EX_OK" ;;
  esac
done

require_dry_run "$@"

case "$ODB_RMAN_TARGET$ODB_RMAN_CATALOG" in
  */*@*|*password=*|*PASSWORD=*)
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext RMAN credential detected; use a wallet-backed connect identifier"
    exit "$EX_SECRET" ;;
esac

build_rman_connect() {
  local conn="TARGET $ODB_RMAN_TARGET"
  [ -n "$ODB_RMAN_CATALOG" ] && conn="$conn CATALOG $ODB_RMAN_CATALOG"
  printf '%s' "$conn"
}

# Idempotency: are there any archived logs NOT yet backed up at least once?
has_unbacked_logs() {
  local sql
  sql="SELECT CASE WHEN COUNT(*) > 0 THEN 'WORK' ELSE 'NONE' END AS state
       FROM v\$archived_log a
       WHERE a.backup_count = 0
         AND a.deleted = 'NO'
         AND a.status = 'A'
         AND a.dest_id = (SELECT MIN(dest_id) FROM v\$archived_log WHERE status='A');"
  connect_db "$SKILL" "$TASK" "$sql" 2>/dev/null | grep -q "WORK"
}

render_template() {
  local out="$1"
  awk -v del="$DELETE_INPUT" '
    /^# >>> BEGIN DELETE-BRANCH/ { in_del=1; print; next }
    /^# <<< END DELETE-BRANCH/   { in_del=0; print; next }
    {
      line=$0
      # uncomment the DELETE branch: strip "# " after any leading indentation.
      if (in_del==1 && del=="YES") { sub(/^([[:space:]]*)# ?/, "\\1", line) }
      print line
    }
  ' "$RMAN_TEMPLATE" > "$out"
}

run_rman() {
  local mode="$1"
  local connect; connect="$(build_rman_connect)"
  local stamp; stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local rendered="/tmp/odb_${SKILL}_${TASK}_${stamp}.rman"

  render_template "$rendered"

  if [ "$mode" = "VALIDATE" ]; then
    # Keep CROSSCHECK/SHOW/LIST (read-mostly); suppress the mutating RUN{} and any
    # uncommented DELETE line so dry-run changes nothing.
    awk '
      /^RUN[[:space:]]*\{/ {inrun=1; print "# [dry-run] BACKUP block suppressed:"; print "# " $0; next}
      inrun==1 { print "# " $0; if ($0 ~ /^\}/) inrun=0; next }
      /^DELETE / { print "# [dry-run] " $0; next }
      { print }
    ' "$rendered" > "$rendered.val" && mv "$rendered.val" "$rendered"
  fi

  if ! command -v "$ODB_RMAN_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "rman binary '$ODB_RMAN_BIN' not found"
    rm -f "$rendered"; return "$EX_CONNECT"
  fi

  local rc=0
  set +e
  # shellcheck disable=SC2086
  "$ODB_RMAN_BIN" $connect @"$rendered" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  rm -f "$rendered"
  return "$rc"
}

main() {
  [ "$USE_STANDBY" = "true" ] && log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok target=standby -- "Data Guard offload: targeting physical standby"

  if ! has_unbacked_logs; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "no archived logs awaiting backup; skipping"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] Validating RMAN ARCHIVELOG plan (delete_input=$DELETE_INPUT; nothing changed):" >&2
    if run_rman VALIDATE; then
      log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: RMAN plan validated; nothing backed up or deleted"
      exit "$EX_OK"
    fi
    log_event "$SKILL" "$TASK" "$TIER" true fail code="$EX_GENERAL" -- "dry-run validation failed"
    exit "$EX_GENERAL"
  fi

  # Precheck routed through connect_db (the sanctioned, redacting, secret-guarded
  # helper) instead of re-spawning sqlcl by hand.
  precheck_conn() { connect_db "$SKILL" "$TASK" "SELECT log_mode FROM v\$database;"; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "instance reachable + archivelog mode" -- precheck_conn; then
    exit "$EX_PRECHECK"
  fi

  if ! run_rman EXECUTE; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "RMAN archivelog backup failed"
    exit "$EX_GENERAL"
  fi

  # postcheck: every archived log should now have backup_count >= 1, i.e.
  # has_unbacked_logs must return non-zero. postcheck runs the command in THIS
  # shell, so define a tiny verify wrapper that inverts the function's result.
  verify_all_backed_up() { ! has_unbacked_logs; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "all archived logs backed up" -- verify_all_backed_up; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "archived logs remain unbacked after run"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false archivelog_backup_completed 1
  log_event "$SKILL" "$TASK" "$TIER" false ok delete_input="$DELETE_INPUT" -- "RMAN archivelog backup completed and verified"
  exit "$EX_OK"
}

main
