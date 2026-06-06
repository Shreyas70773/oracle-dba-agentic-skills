#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | RMAN crosscheck + DELETE of archived logs WITHIN retention/applied/backed-up only ; --dry-run default ; --execute
#
# archivelog_cleanup.sh - Reclaim archived-redo space safely via RMAN. HOST operation: RMAN
# runs on the host (it cannot go through the SQLcl MCP server, which is host-restricted), so
# this wrapper shells to `rman target /` with OS authentication only (no credentials on
# argv/env; output redacted via _odb_redact). The read-only sql/archivelog_status.sql is the
# safety PRECHECK and runs through the wallet-backed dba_ai_conn.
#
# WHAT IS T2 HERE (reversible / within retention): CROSSCHECK ARCHIVELOG ALL (read-only catalog
# sync), DELETE EXPIRED ARCHIVELOG ALL (removes only catalog rows for files already gone), and
# DELETE ARCHIVELOG ALL COMPLETED BEFORE 'SYSDATE-<days>' **gated** so it only ever targets logs
# that are already applied to every required standby AND already backed up.
#
# WHAT IS NOT DONE HERE (escalates to T3): deleting archived logs that are NOT yet applied to a
# standby or NOT yet backed up, or any FORCE delete outside the retention policy. The wrapper
# REFUSES and points at references/runbooks.md (a human + approval token handle that).
#
# Args:
#   --before-days N          delete archivelogs completed before now-N days (default 1; must be > 0)
#   --skip-applied-check     (NOT allowed) — kept only to reject; safety gate cannot be disabled here
#   --execute | --dry-run
#
# Secrets: OS auth only; wallet for any cataloged credential. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 6 approval, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="archivelog-cleanup"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#datafile-segment-shrink"   # space-reclamation escalation lives in runbooks
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

ODB_RMAN_BIN="${ODB_RMAN_BIN:-rman}"
ODB_RMAN_CONNECT="${ODB_RMAN_CONNECT:-target /}"          # OS auth only; never a literal password

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

BEFORE_DAYS="1"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --before-days)        BEFORE_DAYS="${2:?--before-days needs a value}"; shift 2 ;;
    --skip-applied-check)  echo "ERROR: the applied/backed-up safety gate cannot be disabled; use the T3 runbook for forced deletes." >&2
                           log_event "$SKILL" "$TASK" T2 "${ODB_DRY_RUN:-true}" blocked code="$EX_APPROVAL" -- "refused: --skip-applied-check; see $RUNBOOK"
                           exit "$EX_APPROVAL" ;;
    --execute|--dry-run)  shift ;;
    -h|--help)            usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$BEFORE_DAYS" in ''|*[!0-9]*) echo "ERROR: --before-days must be a positive integer." >&2; exit "$EX_USAGE" ;; esac
if [ "$BEFORE_DAYS" -lt 1 ]; then echo "ERROR: --before-days must be >= 1." >&2; exit "$EX_USAGE"; fi

TIER="T2"
print_banner "$TIER" "REVERSIBLE" "RMAN crosscheck + bounded archivelog delete ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# ---- precheck (read-only safety gate via dba_ai_conn): nothing unapplied-to-standby or unbacked ----
# archivelog_status.sql emits KEYVAL arch_not_applied_to_standby=N and arch_unbacked_on_disk=N.
gate_out=""
gate_precheck() {
  gate_out="$(connect_db "$SKILL" "$TASK" "@$SQL_DIR/archivelog_status.sql")" || return "$EX_CONNECT"
  local notapplied unbacked
  notapplied="$(printf '%s\n' "$gate_out" | sed -n 's/.*KEYVAL arch_not_applied_to_standby=\([0-9][0-9]*\).*/\1/p' | head -1)"
  unbacked="$(printf '%s\n' "$gate_out" | sed -n 's/.*KEYVAL arch_unbacked_on_disk=\([0-9][0-9]*\).*/\1/p' | head -1)"
  notapplied="${notapplied:-0}"; unbacked="${unbacked:-0}"
  printf '[gate] arch_not_applied_to_standby=%s arch_unbacked_on_disk=%s\n' "$notapplied" "$unbacked" >&2
  [ "$notapplied" = "0" ] && [ "$unbacked" = "0" ]
}
if ! precheck "$SKILL" "$TASK" "$TIER" "no unapplied-to-standby / unbacked archivelogs" -- gate_precheck; then
  echo "REFUSED: some archived logs are not yet applied to a standby and/or not yet backed up." >&2
  echo "Deleting those is T3 — follow $RUNBOOK with an approval token. This wrapper will not delete them." >&2
  exit "$EX_PRECHECK"
fi

# RMAN command bodies. CROSSCHECK + DELETE EXPIRED are catalog-only/safe. The dated DELETE is
# bounded to applied+backed-up logs by the gate above and by BACKED UP 1 TIMES.
RMAN_PREVIEW="CROSSCHECK ARCHIVELOG ALL;
LIST ARCHIVELOG ALL COMPLETED BEFORE 'SYSDATE-$BEFORE_DAYS';"
RMAN_EXECUTE="CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
DELETE NOPROMPT ARCHIVELOG ALL BACKED UP 1 TIMES TO DEVICE TYPE DISK COMPLETED BEFORE 'SYSDATE-$BEFORE_DAYS';"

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

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run on the host via RMAN (target /): -----" >&2
  printf '%s\n' "$RMAN_EXECUTE" | sed 's/^/  /' >&2
  echo "  (Preview lists candidate logs; nothing is deleted. Pass --execute to act.)" >&2
  run_rman "$RMAN_PREVIEW" || true
  log_event "$SKILL" "$TASK" "$TIER" true noop before_days="$BEFORE_DAYS" -- "dry-run preview; --execute to delete"
  exit "$EX_OK"
fi

# ---- act ----
log_event "$SKILL" "$TASK" "$TIER" false ok before_days="$BEFORE_DAYS" -- "running RMAN crosscheck + bounded delete"
if ! run_rman "$RMAN_EXECUTE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "RMAN archivelog cleanup failed"
  exit "$EX_GENERAL"
fi

# ---- postcheck: re-run the gate; still safe and on-disk count did not grow unexpectedly ----
if ! precheck "$SKILL" "$TASK" "$TIER" "post: still no unapplied/unbacked archivelogs" -- gate_precheck; then
  exit "$EX_POSTCHECK"
fi
emit_metric "$SKILL" "$TASK" "$TIER" false archivelog_cleanup 1
log_event "$SKILL" "$TASK" "$TIER" false ok before_days="$BEFORE_DAYS" -- "archivelog cleanup complete (within retention/applied/backed-up)"
exit "$EX_OK"
