#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | size/age-threshold rotation of a listener/alert log (copy+truncate) ; --dry-run default ; --execute
#
# log_rotate.sh - Rotate a text listener.log / alert_<SID>.log to reclaim space. HOST operation:
# these logs are plain files on the host. Rotation is COPY+TRUNCATE (preserve the inode so the
# listener/DB keeps writing to the same open handle), then gzip the copy and prune rotated copies
# older than --keep-days. It NEVER deletes datafiles/redo/controlfiles/backups.
#
# WHAT IS T2 HERE (reversible / threshold-bounded): a copy of the current log is kept (compressed)
# before the live file is truncated, so the content is not lost. Rotation only happens when the
# file exceeds --max-mb (size threshold) — otherwise it is an idempotent no-op. For the ADR XML
# alert log / listener log.xml, use diag_cleanup.sh (ADRCI purge); this handles the legacy/text logs.
#
# Args:
#   --log-file PATH        the listener/alert text log to rotate (required)
#   --max-mb N             rotate only if the file is larger than N MB (default 100; >= 1)
#   --keep-days N          prune rotated *.gz copies older than N days (default 30; >= 1)
#   --execute | --dry-run
#
# Secrets: none used; filesystem only. No DB credentials. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="log-rotate"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

LOG_FILE=""; MAX_MB="100"; KEEP_DAYS="30"
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --log-file)  LOG_FILE="${2:?--log-file needs a value}"; shift 2 ;;
    --max-mb)    MAX_MB="${2:?--max-mb needs a value}"; shift 2 ;;
    --keep-days) KEEP_DAYS="${2:?--keep-days needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

[ -n "$LOG_FILE" ] || { echo "ERROR: --log-file is required." >&2; usage; exit "$EX_USAGE"; }
case "$MAX_MB"    in ''|*[!0-9]*) echo "ERROR: --max-mb must be a positive integer." >&2; exit "$EX_USAGE" ;; esac
case "$KEEP_DAYS" in ''|*[!0-9]*) echo "ERROR: --keep-days must be a positive integer." >&2; exit "$EX_USAGE" ;; esac
[ "$MAX_MB" -ge 1 ]    || { echo "ERROR: --max-mb must be >= 1." >&2; exit "$EX_USAGE"; }
[ "$KEEP_DAYS" -ge 1 ] || { echo "ERROR: --keep-days must be >= 1." >&2; exit "$EX_USAGE"; }
if ! _odb_assert_no_plaintext_secret "$LOG_FILE"; then
  log_event "$SKILL" "$TASK" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext secret in path arg"; exit "$EX_SECRET"
fi

TIER="T2"
print_banner "$TIER" "REVERSIBLE" "rotate $LOG_FILE if > ${MAX_MB}MB (copy+truncate) ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

if [ ! -f "$LOG_FILE" ]; then
  echo "NOOP: log file '$LOG_FILE' does not exist; nothing to rotate." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop log="$LOG_FILE" -- "log file absent; idempotent no-op"
  exit "$EX_OK"
fi

cur_bytes="$(wc -c < "$LOG_FILE" | tr -d ' ')"
max_bytes=$(( MAX_MB * 1048576 ))
cur_mb=$(( cur_bytes / 1048576 ))
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
rotated="${LOG_FILE}.${stamp}"
log_dir="$(dirname "$LOG_FILE")"
base="$(basename "$LOG_FILE")"

# rotated-copy prune candidate count (age-based; only this log's own *.gz rotations).
prune_candidates() {
  find "$log_dir" -maxdepth 1 -type f -name "${base}.*.gz" -mtime +"$KEEP_DAYS" 2>/dev/null | wc -l | tr -d ' '
}

# ---- below threshold -> idempotent no-op (but still prune old rotations if executing) ----
if [ "$cur_bytes" -le "$max_bytes" ]; then
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] $LOG_FILE is ${cur_mb}MB <= ${MAX_MB}MB threshold: would NOT rotate -----" >&2
    echo "  would prune $(prune_candidates) rotated ${base}.*.gz older than ${KEEP_DAYS}d" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop log="$LOG_FILE" size_mb="$cur_mb" -- "below threshold; preview only"
    exit "$EX_OK"
  fi
  pruned="$(prune_candidates)"
  find "$log_dir" -maxdepth 1 -type f -name "${base}.*.gz" -mtime +"$KEEP_DAYS" -delete 2>/dev/null || true
  log_event "$SKILL" "$TASK" "$TIER" false noop log="$LOG_FILE" size_mb="$cur_mb" pruned="$pruned" -- "below threshold; no rotation; old rotations pruned"
  exit "$EX_OK"
fi

# ---- dry-run preview (over threshold) ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] $LOG_FILE is ${cur_mb}MB > ${MAX_MB}MB: would rotate -----" >&2
  echo "  cp '$LOG_FILE' '$rotated' ; gzip '$rotated' ; : > '$LOG_FILE'   (copy+truncate; preserves inode)" >&2
  echo "  then prune $(prune_candidates) rotated ${base}.*.gz older than ${KEEP_DAYS}d" >&2
  echo "  (Nothing changed. Pass --execute to act.)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop log="$LOG_FILE" size_mb="$cur_mb" -- "over threshold; preview only; --execute to rotate"
  exit "$EX_OK"
fi

# ---- act: copy then truncate (preserve inode so the writer keeps its open handle) ----
log_event "$SKILL" "$TASK" "$TIER" false ok log="$LOG_FILE" size_mb="$cur_mb" -- "rotating (copy+truncate)"
if ! cp "$LOG_FILE" "$rotated"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" log="$LOG_FILE" -- "copy of log failed"
  exit "$EX_GENERAL"
fi
gzip -f "$rotated" 2>/dev/null || true        # best-effort compression; rotated copy is safe either way
: > "$LOG_FILE"                               # truncate in place (inode preserved)

# prune old rotated copies
pruned="$(prune_candidates)"
find "$log_dir" -maxdepth 1 -type f -name "${base}.*.gz" -mtime +"$KEEP_DAYS" -delete 2>/dev/null || true

# ---- postcheck: the live log is now smaller than the threshold and a rotated copy exists ----
post_check() {
  local now
  now="$(wc -c < "$LOG_FILE" | tr -d ' ')"
  [ "$now" -le "$max_bytes" ] && { [ -f "${rotated}.gz" ] || [ -f "$rotated" ]; }
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "live log truncated below threshold + rotated copy kept" -- post_check; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false log_rotated_mb "$cur_mb"
log_event "$SKILL" "$TASK" "$TIER" false ok log="$LOG_FILE" rotated="${rotated}.gz" pruned="$pruned" -- "log rotated and old copies pruned"
exit "$EX_OK"
