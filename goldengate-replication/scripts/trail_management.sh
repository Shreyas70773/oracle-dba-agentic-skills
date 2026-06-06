#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# GoldenGate trail-file management (purge/retention) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# WHAT THIS DOES (reversible L2 half of the L3 "Trail file management" task):
#   * Reports trail-file inventory under a trail directory (count, size, age, span).
#   * Purges trail files that are BOTH (a) older than --retention-hours AND (b) safely
#     consumed -- i.e. their sequence number is strictly less than the minimum trail
#     sequence still referenced by any downstream process checkpoint. The "min still
#     needed" sequence is supplied via --min-seq (you obtain it from the admin client:
#     `INFO REPLICAT <r>, DETAIL` / `INFO EXTRACT <pump>, DETAIL` -> current read
#     checkpoint trail seqno). If --min-seq is omitted the script will NOT delete
#     anything by sequence and falls back to age-only with an extra safety margin.
#   * Idempotent: nothing eligible -> no-op (exit 0). Re-running after a purge is a
#     clean no-op.
#   * Dry-run is DEFAULT: lists exactly which files WOULD be deleted, deletes nothing.
#
# WHY THIS IS T2 (reversible / low blast-radius): deleting an ALREADY-CONSUMED trail
#   file is reversible operationally -- the data has been applied downstream, and the
#   recommended path is to purge via the GoldenGate-managed retention (PURGEOLDEXTRACTS
#   / Microservices purge rules). This script enforces the same safety (consumed +
#   aged) and previews first. Deleting a trail that is STILL NEEDED would force a
#   resync/re-instantiation -> that recovery path is TIER 3 in
#   references/runbooks.md#trail-management. This script refuses to cross that line.
#
# Trails are OS files; this is mechanism "script" (SQLcl MCP cannot touch host files).
# Will later front the guarded oracle-dba-ops MCP.
#
# Usage:
#   trail_management.sh --trail-dir /u01/ogg/dirdat --prefix ec [options]
#
# Options:
#   --trail-dir PATH       directory holding trail files (required)
#   --prefix STR           2-char trail prefix, e.g. ec / aa (required)
#   --retention-hours N    only purge files older than N hours (default 168 = 7d)
#   --min-seq N            minimum trail seqno STILL needed downstream; files with
#                          seqno < N are purge-eligible (from INFO ... DETAIL). If
#                          omitted -> age-only mode with a doubled retention margin.
#   --keep-min N           always keep at least the N most-recent files (default 2)
#   --execute              actually delete (otherwise preview only)
#   --dry-run              force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 5 dryrun-guard,
#   7 postcheck).

set -euo pipefail

SKILL="goldengate"
TASK="trail-management"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "GoldenGate trail purge ; consumed+aged only ; --dry-run default ; --execute to act"

usage() { sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

TRAIL_DIR=""
PREFIX=""
RETENTION_HOURS="168"
MIN_SEQ=""
KEEP_MIN="2"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --trail-dir)       TRAIL_DIR="${2:?}"; shift 2 ;;
    --prefix)          PREFIX="${2:?}"; shift 2 ;;
    --retention-hours) RETENTION_HOURS="${2:?}"; shift 2 ;;
    --min-seq)         MIN_SEQ="${2:?}"; shift 2 ;;
    --keep-min)        KEEP_MIN="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)         usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
if [ -z "$TRAIL_DIR" ] || [ -z "$PREFIX" ]; then
  echo "ERROR: --trail-dir and --prefix are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --trail-dir/--prefix"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$RETENTION_HOURS" | grep -Eq '^[0-9]+$'; then
  echo "ERROR: --retention-hours must be a non-negative integer." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --retention-hours"
  exit "$EX_USAGE"
fi
if [ -n "$MIN_SEQ" ] && ! printf '%s' "$MIN_SEQ" | grep -Eq '^[0-9]+$'; then
  echo "ERROR: --min-seq must be an integer (trail seqno)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --min-seq"
  exit "$EX_USAGE"
fi

# ---- precheck: trail directory exists ----
trail_dir_precheck() { [ -d "$TRAIL_DIR" ]; }
if ! precheck "$SKILL" "$TASK" "$TIER" "trail dir $TRAIL_DIR exists" -- trail_dir_precheck; then
  exit "$EX_PRECHECK"
fi

# Age-only fallback uses a doubled margin when no min-seq is supplied.
EFFECTIVE_HOURS="$RETENTION_HOURS"
SEQ_MODE="seq"
if [ -z "$MIN_SEQ" ]; then
  SEQ_MODE="age-only"
  EFFECTIVE_HOURS=$((RETENTION_HOURS * 2))
  echo "[warn] --min-seq omitted: age-only mode with doubled retention (${EFFECTIVE_HOURS}h). Supply --min-seq from 'INFO <proc>, DETAIL' for precise purge." >&2
fi

# Trail files are named <prefix><6-digit-seq> (e.g. ec000001) in modern OGG, or
# <prefix>NNNNNN. We match prefix + trailing digits and derive the seqno.
NOW_EPOCH="$(date -u +%s)"
CUTOFF_EPOCH=$(( NOW_EPOCH - EFFECTIVE_HOURS * 3600 ))

# Build the sorted list of trail files (oldest first) so --keep-min protects newest.
mapfile -t ALL_TRAILS < <(
  find "$TRAIL_DIR" -maxdepth 1 -type f -name "${PREFIX}*" 2>/dev/null \
    | sed -E "s#.*/##" \
    | grep -E "^${PREFIX}[0-9]+$" \
    | sort
)

TOTAL="${#ALL_TRAILS[@]}"
if [ "$TOTAL" -eq 0 ]; then
  echo "[noop] No trail files matching '${PREFIX}*' in $TRAIL_DIR." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop trail_dir="$TRAIL_DIR" prefix="$PREFIX" -- "no trail files; idempotent no-op"
  exit "$EX_OK"
fi

# Determine how many newest files to always protect.
PROTECT_FROM_IDX=$(( TOTAL - KEEP_MIN ))
[ "$PROTECT_FROM_IDX" -lt 0 ] && PROTECT_FROM_IDX=0

ELIGIBLE=()
idx=0
for f in "${ALL_TRAILS[@]}"; do
  # protect the newest --keep-min files
  if [ "$idx" -ge "$PROTECT_FROM_IDX" ]; then idx=$((idx+1)); continue; fi
  full="$TRAIL_DIR/$f"
  # seqno = trailing digits
  seq="$(printf '%s' "$f" | sed -E "s/^${PREFIX}0*([0-9]+)$/\1/")"
  # age gate
  mtime="$(stat -c %Y "$full" 2>/dev/null || stat -f %m "$full" 2>/dev/null || echo "$NOW_EPOCH")"
  if [ "$mtime" -ge "$CUTOFF_EPOCH" ]; then idx=$((idx+1)); continue; fi
  # sequence gate (only in seq mode): must be strictly below min still-needed seq
  if [ "$SEQ_MODE" = "seq" ]; then
    if [ -n "$seq" ] && [ "$seq" -ge "$MIN_SEQ" ] 2>/dev/null; then idx=$((idx+1)); continue; fi
  fi
  ELIGIBLE+=("$full")
  idx=$((idx+1))
done

ELIG_COUNT="${#ELIGIBLE[@]}"

echo "===== trail inventory =====" >&2
echo "dir=$TRAIL_DIR prefix=$PREFIX total=$TOTAL keep_min=$KEEP_MIN mode=$SEQ_MODE retention_h=$EFFECTIVE_HOURS min_seq=${MIN_SEQ:-n/a}" >&2
echo "purge_eligible=$ELIG_COUNT" >&2

if [ "$ELIG_COUNT" -eq 0 ]; then
  echo "[noop] No trail files are both consumed and aged past retention." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop trail_dir="$TRAIL_DIR" total="$TOTAL" eligible=0 mode="$SEQ_MODE" -- "nothing eligible; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would delete these trail files -----" >&2
  for f in "${ELIGIBLE[@]}"; do echo "  $f" >&2; done
  echo "----- [dry-run] PREFERRED native path: configure GoldenGate-managed retention -----" >&2
  echo "  Classic Extract/pump param: PURGEOLDEXTRACTS ${TRAIL_DIR}/${PREFIX}*, USECHECKPOINTS, MINKEEPHOURS ${RETENTION_HOURS}" >&2
  echo "  Microservices: define a Purge Trail task in the deployment (Admin Service) instead of OS rm." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop trail_dir="$TRAIL_DIR" eligible="$ELIG_COUNT" mode="$SEQ_MODE" -- "dry-run preview; --execute to purge"
  exit "$EX_OK"
fi

# ---- EXECUTE ----
log_event "$SKILL" "$TASK" "$TIER" false ok trail_dir="$TRAIL_DIR" eligible="$ELIG_COUNT" mode="$SEQ_MODE" min_seq="${MIN_SEQ:-na}" -- "purging consumed+aged trail files"
DELETED=0
for f in "${ELIGIBLE[@]}"; do
  if rm -f -- "$f"; then
    DELETED=$((DELETED+1))
  else
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" file="$f" -- "failed to delete trail file"
  fi
done

# ---- postcheck: none of the deleted files remain ----
trail_purge_postcheck() {
  local g
  for g in "${ELIGIBLE[@]}"; do [ -e "$g" ] && return 1; done
  return 0
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "purged trail files no longer present" -- trail_purge_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false trail_files_deleted "$DELETED"
log_event "$SKILL" "$TASK" "$TIER" false ok deleted="$DELETED" trail_dir="$TRAIL_DIR" -- "trail purge complete"
exit "$EX_OK"
