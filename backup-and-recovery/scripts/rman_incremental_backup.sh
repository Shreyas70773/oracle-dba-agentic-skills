#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_incremental_backup.sh - Scheduled RMAN INCREMENTAL backup. Supports:
#   * level 0  (--level 0)             : full base for the incremental chain
#   * level 1  (--level 1)             : differential (default) or cumulative
#   * incrementally-updated image copy (--iub) : RECOVER COPY + level-1 delta so
#     future restores are near-instant.
# Sources oracle-dba-common helpers; never reinvents connect/log/guard logic.
#
# Behaviour mirrors rman_full_backup.sh:
#   --dry-run (DEFAULT) connect + VALIDATE plan, back up nothing.
#   --execute           precheck -> RMAN -> postcheck.
#   Idempotent: a successful matching incremental within the window => noop.
#   --standby           Data Guard offload to the physical standby.
#
# Secrets: wallet-backed RMAN connect identifier only (see rman_full_backup.sh).
# 19c & 23ai EE: identical syntax; BCT note in references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="backup"
TASK="incremental-backup"
TIER="T2"
RMAN_TEMPLATE="$SCRIPT_DIR/../rman/incr.rman"

ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
ODB_RMAN_TARGET="${ODB_RMAN_TARGET:-/}"
ODB_RMAN_CATALOG="${ODB_RMAN_CATALOG:-}"
WINDOW_HOURS="${ODB_INCR_WINDOW_HOURS:-20}"
USE_STANDBY="false"

LEVEL="1"
KIND=""             # empty => DIFFERENTIAL (RMAN default); set CUMULATIVE on demand
IUB="NO"

print_banner "$TIER" "REVERSIBLE" "RMAN INCREMENTAL backup ; --dry-run default, --execute to act"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--level 0|1] [--cumulative] [--iub] [--standby] [--window-hours N]
  --level 0|1     incremental level (default 1)
  --cumulative    level-1 cumulative instead of differential
  --iub           incrementally-updated image-copy strategy (RECOVER COPY + level1)
  --standby       Data Guard offload to physical standby
  --window-hours N "already done" window in hours (default $WINDOW_HOURS)
EOF
}

prev=""
for a in "$@"; do
  case "$a" in
    --cumulative) KIND="CUMULATIVE" ;;
    --iub)        IUB="YES" ;;
    --standby)    USE_STANDBY="true" ;;
    -h|--help)    usage; exit "$EX_OK" ;;
  esac
  [ "$prev" = "--level" ] && LEVEL="$a"
  [ "$prev" = "--window-hours" ] && WINDOW_HOURS="$a"
  prev="$a"
done

case "$LEVEL" in 0|1) : ;; *) echo "ERROR: --level must be 0 or 1" >&2; exit "$EX_USAGE";; esac
# IUB only makes sense as a level-1 roll-forward strategy.
if [ "$IUB" = "YES" ] && [ "$LEVEL" != "1" ]; then
  echo "ERROR: --iub implies a level-1 delta; do not combine with --level 0" >&2
  exit "$EX_USAGE"
fi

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

# Idempotency: matching incremental (or roll-forward) completed within window?
# The IUB strategy is NOT a backup set — it rolls forward an image copy via
# RECOVER COPY OF DATABASE (tag 'ODB_IUB'). Detecting it via input_type='DB INCR'
# in v$rman_backup_job_details would wrongly match an ordinary nightly level-1 (and
# vice-versa), so the IUB path verifies an image copy tagged 'ODB_IUB' was applied
# within the window via v$datafile_copy (present on 19c and 23ai). The non-IUB path
# checks v$rman_backup_job_details for the matching backup-set job.
already_done() {
  local sql
  if [ "$IUB" = "YES" ]; then
    sql="SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
         FROM v\$datafile_copy c
         WHERE c.tag = 'ODB_IUB'
           AND c.status = 'A'
           AND c.completion_time > SYSDATE - ($WINDOW_HOURS/24);"
  else
    local want_type="DB INCR"
    [ "$LEVEL" = "0" ] && want_type="DB FULL"
    sql="SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
         FROM v\$rman_backup_job_details j
         WHERE j.input_type = '$want_type'
           AND j.status = 'COMPLETED'
           AND j.end_time > SYSDATE - ($WINDOW_HOURS/24);"
  fi
  connect_db "$SKILL" "$TASK" "$sql" 2>/dev/null | grep -q "FRESH"
}

render_template() {
  # $1 = output path. Substitute &&LVL/&&KIND/&&IUB and activate ONE branch.
  local out="$1"
  awk -v lvl="$LEVEL" -v kind="$KIND" -v iub="$IUB" '
    BEGIN { in_iub=0; in_std=0 }
    /^# >>> BEGIN IUB-BRANCH/ { in_iub=1; print; next }
    /^# <<< END IUB-BRANCH/   { in_iub=0; print; next }
    /^# >>> BEGIN STD-BRANCH/ { in_std=1; print; next }
    /^# <<< END STD-BRANCH/   { in_std=0; print; next }
    {
      line=$0
      # uncomment IUB branch: strip the "# " that follows any leading indentation.
      if (in_iub==1 && iub=="YES") { sub(/^([[:space:]]*)# ?/, "\\1", line) }
      # comment STD branch: prefix "# " after any leading indentation.
      if (in_std==1 && iub=="YES") { if (line !~ /^[[:space:]]*#/) sub(/^([[:space:]]*)/, "\\1# ", line) }
      # (when iub==NO the file already has STD active and IUB commented)
      gsub(/&&LVL/, lvl, line)
      gsub(/&&KIND/, kind, line)
      gsub(/&&IUB/, iub, line)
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
    # comment out the mutating RUN{} block; keep SHOW/LIST/REPORT/VALIDATE.
    awk '
      /^RUN[[:space:]]*\{/ {inrun=1; print "# [dry-run] BACKUP block suppressed:"; print "# " $0; next}
      inrun==1 { print "# " $0; if ($0 ~ /^\}/) inrun=0; next }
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
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok level="$LEVEL" kind="${KIND:-DIFFERENTIAL}" iub="$IUB" -- "incremental strategy selected"

  if already_done; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop window_h="$WINDOW_HOURS" level="$LEVEL" -- "matching incremental already present within window; skipping"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] Validating RMAN INCREMENTAL plan (level=$LEVEL iub=$IUB; no backup taken):" >&2
    if run_rman VALIDATE; then
      log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: RMAN plan validated; nothing backed up"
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
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" level="$LEVEL" -- "RMAN incremental backup failed"
    exit "$EX_GENERAL"
  fi

  if ! postcheck "$SKILL" "$TASK" "$TIER" "completed incremental backup present" -- already_done; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "no completed incremental found after run"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false "incremental_l${LEVEL}_completed" 1
  log_event "$SKILL" "$TASK" "$TIER" false ok level="$LEVEL" iub="$IUB" -- "RMAN incremental backup completed and verified"
  exit "$EX_OK"
}

main
