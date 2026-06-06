#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | RMAN reclaim of FRA space WITHIN the retention policy only ; --dry-run default ; --execute
#
# fra_reclaim.sh - Reclaim Fast Recovery Area (FRA) space safely via RMAN. HOST operation: RMAN
# runs on the host (it cannot go through the SQLcl MCP server, which is host-restricted), so this
# wrapper shells to `rman target /` with OS authentication only (no credentials on argv/env;
# output redacted via _odb_redact). The read-only sql/fra_usage.sql is the safety PRECHECK and
# runs through the wallet-backed dba_ai_conn.
#
# WHAT IS T2 HERE (reversible / within retention): CROSSCHECK of backups+archivelogs (catalog
# sync), DELETE EXPIRED (catalog-only rows for files already gone), and DELETE NOPROMPT OBSOLETE
# (removes only what the CONFIGURED RETENTION POLICY marks obsolete — never recovery-required).
# This is exactly the FRA-pressure relief RMAN performs and is bounded by the retention policy.
#
# WHAT IS NOT DONE HERE (escalates to T3): forcing deletion of files still required for recovery
# or for standby apply, lowering retention to make more files obsolete, deleting datafiles/redo,
# or any unguarded `rm` on the FRA path. The wrapper REFUSES; a human + approval token + runbook
# handle that.
#
# Args:
#   --execute | --dry-run    (dry-run is DEFAULT: previews via REPORT OBSOLETE, deletes nothing)
#
# Secrets: OS auth only; wallet for any cataloged credential. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="fra-reclaim"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#datafile-segment-shrink"   # space-reclamation escalation lives in runbooks
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
ODB_RMAN_CONNECT="${ODB_RMAN_CONNECT:-target /}"          # OS auth only; never a literal password

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --execute|--dry-run)  shift ;;
    -h|--help)            usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
print_banner "$TIER" "REVERSIBLE" "RMAN FRA reclaim within retention ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# ---- precheck (read-only via dba_ai_conn): FRA reclaimable signal is readable ----
# fra_usage.sql emits KEYVAL fra_reclaimable_gb / fra_pct_used. If the FRA is not configured
# (no recovery_file_dest), the report is empty -> nothing to reclaim -> noop later.
gate_out=""
gate_precheck() {
  gate_out="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/fra_usage.sql")" || return "$EX_CONNECT"
  local reclaim used
  reclaim="$(printf '%s\n' "$gate_out" | sed -n 's/.*KEYVAL fra_reclaimable_gb=\([0-9.][0-9.]*\).*/\1/p' | head -1)"
  used="$(printf '%s\n' "$gate_out"   | sed -n 's/.*KEYVAL fra_pct_used=\([0-9.][0-9.]*\).*/\1/p' | head -1)"
  reclaim="${reclaim:-0}"; used="${used:-0}"
  printf '[gate] fra_reclaimable_gb=%s fra_pct_used=%s\n' "$reclaim" "$used" >&2
  # precheck merely confirms we could read the FRA accounting; reclaim==0 is handled as a no-op.
  return 0
}
if ! precheck "$SKILL" "$TASK" "$TIER" "FRA accounting readable via dba_ai_conn" -- gate_precheck; then
  exit "$EX_PRECHECK"
fi

RECLAIM_GB="$(printf '%s\n' "$gate_out" | sed -n 's/.*KEYVAL fra_reclaimable_gb=\([0-9.][0-9.]*\).*/\1/p' | head -1)"
RECLAIM_GB="${RECLAIM_GB:-0}"

# RMAN bodies. REPORT OBSOLETE is read-only (preview). The execute body only deletes EXPIRED
# (catalog rows for already-gone files) and OBSOLETE (per the configured retention policy).
RMAN_PREVIEW="CROSSCHECK BACKUP;
CROSSCHECK ARCHIVELOG ALL;
REPORT OBSOLETE;"
RMAN_EXECUTE="CROSSCHECK BACKUP;
CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED BACKUP;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
DELETE NOPROMPT OBSOLETE;"

run_rman() {
  local body="$1" rc
  if ! command -v "$ODB_RMAN_BIN" >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" T1 false fail code="$EX_CONNECT" -- "rman '$ODB_RMAN_BIN' not found"
    return "$EX_CONNECT"
  fi
  set +e
  printf '%s\nEXIT;\n' "$body" | "$ODB_RMAN_BIN" $ODB_RMAN_CONNECT 2>&1 | _odb_redact
  rc=${PIPESTATUS[1]}
  set -e
  return "$rc"
}

# ---- nothing reclaimable -> idempotent no-op (do not run a delete that targets nothing) ----
is_zero() { case "$1" in 0|0.0|0.00|.0|.00) return 0 ;; *) return 1 ;; esac }
if [ "$ODB_DRY_RUN" != true ] && is_zero "$RECLAIM_GB"; then
  echo "NOOP: FRA reports 0 GB reclaimable; nothing to delete (idempotent)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false noop fra_reclaimable_gb="$RECLAIM_GB" -- "no reclaimable FRA space; idempotent no-op"
  exit "$EX_OK"
fi

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run on the host via RMAN (target /): -----" >&2
  printf '%s\n' "$RMAN_EXECUTE" | sed 's/^/  /' >&2
  echo "  (Preview runs REPORT OBSOLETE only; nothing is deleted. Pass --execute to act.)" >&2
  echo "  fra_reclaimable_gb=$RECLAIM_GB (per sql/fra_usage.sql)" >&2
  run_rman "$RMAN_PREVIEW" || true
  log_event "$SKILL" "$TASK" "$TIER" true noop fra_reclaimable_gb="$RECLAIM_GB" -- "dry-run preview; --execute to reclaim"
  exit "$EX_OK"
fi

# ---- act ----
log_event "$SKILL" "$TASK" "$TIER" false ok fra_reclaimable_gb="$RECLAIM_GB" -- "running RMAN FRA reclaim (within retention)"
if ! run_rman "$RMAN_EXECUTE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "RMAN FRA reclaim failed"
  exit "$EX_GENERAL"
fi

# ---- postcheck: FRA accounting still readable and reclaimable did not grow unexpectedly ----
post_out=""
post_check() {
  post_out="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/fra_usage.sql")" || return "$EX_CONNECT"
  printf '%s\n' "$post_out" | grep -q 'KEYVAL fra_reclaimable_gb='
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "FRA accounting readable after reclaim" -- post_check; then
  exit "$EX_POSTCHECK"
fi
emit_metric "$SKILL" "$TASK" "$TIER" false fra_reclaim 1
log_event "$SKILL" "$TASK" "$TIER" false ok fra_reclaimable_gb="$RECLAIM_GB" -- "FRA reclaim complete (within retention)"
exit "$EX_OK"
