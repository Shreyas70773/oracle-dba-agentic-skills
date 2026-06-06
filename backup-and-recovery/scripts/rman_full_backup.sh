#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rman_full_backup.sh - Scheduled RMAN FULL (incremental level-0-equivalent)
# database backup PLUS ARCHIVELOG, with control/spfile autobackup. Sources the
# shared oracle-dba-common helpers; never reinvents connect/log/guard logic.
#
# Behaviour:
#   * --dry-run (DEFAULT): connects RMAN, runs the .rman through "rman ... CHECK"
#     style VALIDATE only — prints/validates the plan, backs up NOTHING.
#   * --execute: runs precheck -> RMAN backup -> postcheck (verifies the backupset).
#   * Idempotent: if a successful ODB_FULL backup already completed inside the
#     window (default 20h, override --window-hours N), exits 0 outcome=noop.
#   * Data Guard: pass --standby to target the physical standby (offloaded backup).
#
# Secrets: RMAN target/catalog creds resolve from the Oracle Wallet / external
# password store via the wrapper connection string ($ODB_RMAN_TARGET, which must
# itself be wallet-backed, e.g. "/" with SYSDBA via OS auth, or "@tns_alias"
# using a stored credential). NEVER put a password here or on argv.
#
# 19c & 23ai EE: same RMAN syntax; deltas tracked in references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="backup"
TASK="full-backup"
TIER="T2"
RMAN_TEMPLATE="$SCRIPT_DIR/../rman/full.rman"

# ---- Tunables (env-overridable; NEVER credentials) --------------------------
ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
# Wallet-backed connect identifier ONLY. "/" => OS/SYSDBA auth; "@alias" => stored cred.
ODB_RMAN_TARGET="${ODB_RMAN_TARGET:-/}"
ODB_RMAN_CATALOG="${ODB_RMAN_CATALOG:-}"          # optional "@catalog_alias" (wallet-backed)
WINDOW_HOURS="${ODB_FULL_WINDOW_HOURS:-20}"
USE_STANDBY="false"

print_banner "$TIER" "REVERSIBLE" "RMAN FULL backup ; --dry-run default, --execute to act"

usage() {
  cat >&2 <<EOF
Usage: $0 [--dry-run|--execute] [--standby] [--window-hours N]
  --dry-run        (default) connect + VALIDATE the RMAN plan; back up nothing
  --execute        actually run the full backup
  --standby        target the physical standby (Data Guard offload)
  --window-hours N treat a successful FULL within the last N hours as "already done" (default $WINDOW_HOURS)
EOF
}

# ---- Parse args (dry-run handled by helper; rest here) ----------------------
for a in "$@"; do
  case "$a" in
    --standby) USE_STANDBY="true" ;;
    --window-hours) : ;;            # value consumed below
    --dry-run|--execute) : ;;
    -h|--help) usage; exit "$EX_OK" ;;
  esac
done
# pull --window-hours N
prev=""
for a in "$@"; do
  [ "$prev" = "--window-hours" ] && WINDOW_HOURS="$a"
  prev="$a"
done

require_dry_run "$@"

# ---- RMAN connect string (wallet-backed only) -------------------------------
build_rman_connect() {
  local conn="TARGET $ODB_RMAN_TARGET"
  [ -n "$ODB_RMAN_CATALOG" ] && conn="$conn CATALOG $ODB_RMAN_CATALOG"
  printf '%s' "$conn"
}

# Refuse any password-looking RMAN target (defense in depth atop the wallet rule).
case "$ODB_RMAN_TARGET$ODB_RMAN_CATALOG" in
  */*@*|*password=*|*PASSWORD=*)
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext RMAN credential detected; use a wallet-backed connect identifier"
    exit "$EX_SECRET" ;;
esac

# ---- Idempotency: already a good FULL inside the window? ---------------------
# Queries the DB (read-only) for the most recent COMPLETED level-0 FULL db backup
# via dba_ai_conn; if newer than WINDOW_HOURS, no-op. Scoped to input_type='DB FULL'
# ONLY (NOT 'DB INCR'): an intervening nightly level-1 incremental must NOT suppress
# the scheduled weekly level-0 base, or the backup chain would be weakened.
already_done() {
  local sql
  sql="SELECT CASE WHEN COUNT(*) > 0 THEN 'FRESH' ELSE 'STALE' END AS state
       FROM v\$rman_backup_job_details j
       WHERE j.input_type = 'DB FULL'
         AND j.status = 'COMPLETED'
         AND j.end_time > SYSDATE - ($WINDOW_HOURS/24);"
  connect_db "$SKILL" "$TASK" "$sql" 2>/dev/null | grep -q "FRESH"
}

run_rman() {
  # $1 = "VALIDATE" (dry-run) or "EXECUTE"
  local mode="$1"
  local connect; connect="$(build_rman_connect)"
  local stamp; stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  local rendered="/tmp/odb_${SKILL}_${TASK}_${stamp}.rman"

  if [ "$mode" = "VALIDATE" ]; then
    # Render a NON-MUTATING validation: keep SHOW/LIST/REPORT/VALIDATE lines,
    # comment out the BACKUP RUN block so nothing is written.
    awk '
      /^RUN[[:space:]]*\{/ {inrun=1; print "# [dry-run] BACKUP block suppressed:"; print "# " $0; next}
      inrun==1 { print "# " $0; if ($0 ~ /^\}/) inrun=0; next }
      { print }
    ' "$RMAN_TEMPLATE" > "$rendered"
  else
    cp "$RMAN_TEMPLATE" "$rendered"
  fi

  # On a physical standby, comment out the Data Recovery Advisor line
  # (LIST FAILURE ALL) — DRA is single-instance-primary only and can error or
  # behave differently on a standby; it is advisory and must not fail the backup.
  if [ "$USE_STANDBY" = "true" ]; then
    awk '
      /^# >>> BEGIN DRA-LINE/ { in_dra=1; print; next }
      /^# <<< END DRA-LINE/   { in_dra=0; print; next }
      { if (in_dra==1 && $0 !~ /^[[:space:]]*#/) { print "# [standby] DRA suppressed: " $0 } else { print } }
    ' "$rendered" > "$rendered.tmp" && mv "$rendered.tmp" "$rendered"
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

  if already_done; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop window_h="$WINDOW_HOURS" -- "successful FULL already present within window; skipping"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] Validating RMAN FULL plan (no backup will be taken):" >&2
    if run_rman VALIDATE; then
      log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: RMAN plan validated; nothing backed up"
      exit "$EX_OK"
    fi
    log_event "$SKILL" "$TASK" "$TIER" true fail code="$EX_GENERAL" -- "dry-run validation failed"
    exit "$EX_GENERAL"
  fi

  # ---- execute path -----------------------------------------------------------
  # Precheck routed through connect_db (the sanctioned, redacting, secret-guarded
  # helper) instead of re-spawning sqlcl by hand.
  precheck_conn() { connect_db "$SKILL" "$TASK" "SELECT log_mode FROM v\$database;"; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "instance reachable + archivelog mode" -- precheck_conn; then
    exit "$EX_PRECHECK"
  fi

  if ! run_rman EXECUTE; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "RMAN FULL backup failed"
    exit "$EX_GENERAL"
  fi

  # ---- postcheck: a COMPLETED full/level-0 exists within the window -----------
  # already_done is a read-only DB query; postcheck runs it in this same shell,
  # so the function and helpers stay in scope.
  if ! postcheck "$SKILL" "$TASK" "$TIER" "completed FULL backupset present" -- already_done; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "no completed FULL backup found after run"
    exit "$EX_POSTCHECK"
  fi

  emit_metric "$SKILL" "$TASK" "$TIER" false full_backup_completed 1
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "RMAN FULL backup completed and verified"
  exit "$EX_OK"
}

main
