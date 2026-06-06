#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list/show=T1 read-only ; manualbackup=T2 (--dry-run default ; --execute to act)
#
# ocr_backup.sh - Oracle Cluster Registry (OCR) backup helper for RAC GI.
# Taking an OCR manual backup is REVERSIBLE and low blast-radius: it only WRITES a
# new backup copy, it never modifies the live OCR. That makes "backup" a T2 action.
# RESTORING / REPLACING / repairing OCR or the voting disk is DESTRUCTIVE/STRUCTURAL
# (T3) and lives ONLY in the runbook (references/runbooks.md#ocr-voting) — never here.
#
# Why a script and not SQLcl MCP: ocrconfig/ocrcheck/crsctl are HOST-level GI tools
# (SQLcl MCP restrict 4 = no host commands), so this is mechanism "script". A future
# guarded "oracle-dba-ops" MCP would front it.
#
# Subcommands:
#   list                 (T1) list automatic + manual OCR backups (ocrconfig -showbackup). Read-only.
#   show                 (T1) ocrcheck summary (integrity + which devices). Read-only.
#   manualbackup         (T2) take a manual OCR backup (ocrconfig -manualbackup).
#                        Idempotent guard: if a manual backup younger than --window-hours
#                        (default 24) already exists, no-op. --dry-run default.
#
# PRIVILEGE: ocrconfig -manualbackup must run as ROOT (the GI superuser). This script
# does NOT escalate; run it as root or via an approved sudo wrapper. It detects a
# non-root invocation in the --execute path and refuses cleanly.
#
# Secrets: none. OS authentication only. NEVER pass DB credentials.
# 19c & 23ai: identical ocrconfig surface; deltas (if any) in version-notes.md.
#
# Usage:
#   ocr_backup.sh list
#   ocr_backup.sh show
#   ocr_backup.sh manualbackup [--window-hours N] [--grid-home PATH] [--execute]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
GRID_HOME="${GRID_HOME:-${ORACLE_HOME:-}}"
WINDOW_HOURS="24"

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|show|manualbackup) : ;;
  -h|--help|"") sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'
                [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|show|manualbackup)." >&2
     exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-hours) WINDOW_HOURS="${2:?}"; shift 2 ;;
    --grid-home)    GRID_HOME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; exit "$EX_USAGE" ;;
  esac
done

find_bin() {
  local name="$1"
  if [ -n "$GRID_HOME" ] && [ -x "$GRID_HOME/bin/$name" ]; then printf '%s' "$GRID_HOME/bin/$name"; return 0; fi
  command -v "$name" 2>/dev/null || return 1
}
OCRCONFIG="$(find_bin ocrconfig || true)"
OCRCHECK="$(find_bin ocrcheck || true)"

if [ -z "$OCRCONFIG" ]; then
  echo "ERROR: ocrconfig not found (set --grid-home or ORACLE_HOME). Not a GI host?" >&2
  log_event "$SKILL" "ocr-$SUBCMD" T1 false fail code="$EX_PRECHECK" -- "ocrconfig not found"
  exit "$EX_PRECHECK"
fi

# ============================ LIST / SHOW (T1) =============================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"; TASK="ocr-list"
  print_banner "$TIER" "OBSERVE" "list OCR backups (read-only)"
  set +e
  "$OCRCONFIG" -showbackup 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "ocrconfig -showbackup exited $rc"
    exit "$EX_GENERAL"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "OCR backup list reported"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "show" ]; then
  TIER="T1"; TASK="ocr-show"
  print_banner "$TIER" "OBSERVE" "ocrcheck integrity summary (read-only)"
  if [ -z "$OCRCHECK" ]; then
    echo "ERROR: ocrcheck not found." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "ocrcheck not found"
    exit "$EX_PRECHECK"
  fi
  set +e
  "$OCRCHECK" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  log_event "$SKILL" "$TASK" "$TIER" false ok ocrcheck_rc="$rc" -- "ocrcheck summary reported"
  exit "$EX_OK"
fi

# ============================ MANUALBACKUP (T2) ===========================
TIER="T2"; TASK="ocr-manualbackup"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "OCR manual backup (write-only, never alters live OCR) ; --dry-run default ; --execute to act"

# Idempotency: parse -showbackup, find the newest MANUAL backup, no-op if within window.
# -showbackup lists lines like:  <node> <YYYY/MM/DD HH:MM:SS> <path> <ocr|...>
recent_manual_backup() {
  local out newest_epoch now_epoch age_h
  set +e
  out="$("$OCRCONFIG" -showbackup manual 2>/dev/null)"
  set -e
  [ -z "$out" ] && return 1   # no manual backups at all
  # Extract the first (newest) date/time token "YYYY/MM/DD HH:MM:SS".
  local ts
  ts="$(printf '%s\n' "$out" | grep -Eo '[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | head -1)"
  [ -z "$ts" ] && return 1
  newest_epoch="$(date -d "$(printf '%s' "$ts" | tr '/' '-')" +%s 2>/dev/null || echo 0)"
  [ "$newest_epoch" = "0" ] && return 1
  now_epoch="$(date +%s)"
  age_h=$(( (now_epoch - newest_epoch) / 3600 ))
  [ "$age_h" -lt "$WINDOW_HOURS" ]
}

if recent_manual_backup; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop window_h="$WINDOW_HOURS" -- "recent manual OCR backup already exists within window; skipping"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: $OCRCONFIG -manualbackup -----" >&2
  echo "(writes a NEW OCR backup copy; never touches the live OCR. Idempotent within ${WINDOW_HOURS}h.)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run preview; --execute to take manual OCR backup"
  exit "$EX_OK"
fi

# Execute path needs root (ocrconfig -manualbackup is root-only).
if [ "$(id -u 2>/dev/null || echo 1)" != "0" ]; then
  echo "ERROR: ocrconfig -manualbackup requires root. Re-run as root or via an approved sudo wrapper." >&2
  log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_PRECHECK" -- "manualbackup blocked: not running as root"
  exit "$EX_PRECHECK"
fi

# Precheck: OCR reports healthy before we bother backing it up.
ocr_precheck() { [ -n "$OCRCHECK" ] && "$OCRCHECK" >/dev/null 2>&1; }
if ! precheck "$SKILL" "$TASK" "$TIER" "ocrcheck reports OCR integrity OK" -- ocr_precheck; then
  exit "$EX_PRECHECK"
fi

set +e
"$OCRCONFIG" -manualbackup 2>&1 | _odb_redact
rc=${PIPESTATUS[0]}
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "ocrconfig -manualbackup exited $rc"
  exit "$EX_GENERAL"
fi

# Postcheck: a manual backup now exists within the window.
if ! postcheck "$SKILL" "$TASK" "$TIER" "manual OCR backup present" -- recent_manual_backup; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false ocr_manual_backup_taken 1
log_event "$SKILL" "$TASK" "$TIER" false ok -- "manual OCR backup taken and verified"
exit "$EX_OK"
