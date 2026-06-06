#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | resize-UP / manage autoextend on a datafile or tempfile ; --dry-run preview (default) ; --execute to act
#
# Datafile resize / autoextend management (L1, T2). Wraps sql/datafile_resize.sql via
# the SQLcl MCP saved connection dba_ai_conn (wallet-backed). GROW-ONLY: shrinking a
# datafile below the high-water mark is destructive/structural -> T3 runbook
# (runbooks.md#datafile-segment-shrink). dry-run is DEFAULT; --execute to act.
#
# Idempotent: RESIZE to <= current size = NOOP; AUTOEXTEND to identical settings = NOOP.
#
# Usage:
#   datafile_resize.sh --kind data --file-id 7 --op resize --size 20G [--execute]
#   datafile_resize.sh --kind temp --file-id 3 --op autoextend --next 256M --max 32G --execute
#   datafile_resize.sh --kind data --file-id 7 --op autoextend --mode off --execute
#
# Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="storage"
TASK="datafile-resize-l1"
TIER="T2"
SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"
RUNBOOK="references/runbooks.md#datafile-segment-shrink"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

KIND="data"; FILE_ID=""; OP=""; SIZE=""; AE_MODE="on"; AE_NEXT=""; AE_MAX=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --kind data|temp --file-id N --op resize|autoextend|info
                        [--size 20G] [--mode on|off] [--next 256M] [--max 32G|UNLIMITED]
                        [--execute] [--dry-run]
  --op resize       Grow the file to --size (grow-only; shrink is T3, see runbook).
  --op autoextend   Set autoextend --mode on (--next/--max) or off.
  --op info         Read-only preview of the file's current sizing.
SAFETY: never shrinks a datafile. dry-run default; --execute to act.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --kind)    KIND="${2:?value required}"; shift 2 ;;
    --file-id) FILE_ID="${2:?value required}"; shift 2 ;;
    --op)      OP="${2:?value required}"; shift 2 ;;
    --size)    SIZE="${2:?value required}"; shift 2 ;;
    --mode)    AE_MODE="${2:?value required}"; shift 2 ;;
    --next)    AE_NEXT="${2:?value required}"; shift 2 ;;
    --max)     AE_MAX="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$KIND" in data|temp) : ;; *) echo "ERROR: --kind must be data|temp" >&2; exit "$EX_USAGE" ;; esac
case "$OP"   in resize|autoextend|info) : ;; *) echo "ERROR: --op must be resize|autoextend|info" >&2; exit "$EX_USAGE" ;; esac
case "$FILE_ID" in ''|*[!0-9]*) echo "ERROR: --file-id must be numeric" >&2; exit "$EX_USAGE" ;; esac
case "$AE_MODE" in on|off) : ;; *) echo "ERROR: --mode must be on|off" >&2; exit "$EX_USAGE" ;; esac
if [ "$OP" = resize ] && [ -z "$SIZE" ]; then echo "ERROR: --op resize needs --size" >&2; exit "$EX_USAGE"; fi
if [ "$OP" = autoextend ] && [ "$AE_MODE" = on ] && { [ -z "$AE_NEXT" ] || [ -z "$AE_MAX" ]; }; then
  echo "ERROR: --op autoextend --mode on needs --next and --max" >&2; exit "$EX_USAGE"; fi
# size-like args must match an Oracle size token.
for v in "$SIZE" "$AE_NEXT"; do
  [ -z "$v" ] && continue
  case "$(printf '%s' "$v" | tr 'a-z' 'A-Z')" in [0-9]*[KMGT]) : ;; *) echo "ERROR: bad size token '$v' (use e.g. 256M, 20G)" >&2; exit "$EX_USAGE" ;; esac
done
if [ -n "$AE_MAX" ]; then case "$(printf '%s' "$AE_MAX" | tr 'a-z' 'A-Z')" in [0-9]*[KMGT]|UNLIMITED) : ;; *) echo "ERROR: bad --max '$AE_MAX'" >&2; exit "$EX_USAGE" ;; esac; fi

print_banner "$TIER" REVERSIBLE "datafile $OP (kind=$KIND id=$FILE_ID)"
require_dry_run "$@"

DF_KIND="$(printf '%s' "$KIND" | tr 'a-z' 'A-Z')"
DF_OP="$(printf '%s' "$OP" | tr 'a-z' 'A-Z')"
AE_MODE_U="$(printf '%s' "$AE_MODE" | tr 'a-z' 'A-Z')"

build_payload() {
  local op="$1"
  cat <<EOF
DEFINE DF_KIND = $DF_KIND
DEFINE DF_ID   = $FILE_ID
DEFINE DF_OP   = $op
DEFINE DF_SIZE = ${SIZE:-0K}
DEFINE AE_MODE = $AE_MODE_U
DEFINE AE_NEXT = ${AE_NEXT:-256M}
DEFINE AE_MAX  = ${AE_MAX:-UNLIMITED}
@$SQL_DIR/datafile_resize.sql
EOF
}

# Precheck: connection reachable + file exists.
view="dba_data_files"; [ "$KIND" = temp ] && view="dba_temp_files"
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable + file_id $FILE_ID exists in $view" \
     -- bash -c "connect_db '$SKILL' '$TASK' \"SELECT 1 FROM $view WHERE file_id=$FILE_ID;\" | grep -q 1"; then
  exit "$EX_PRECHECK"
fi

# INFO op is read-only — always allowed, even in dry-run; just runs and exits.
if [ "$OP" = info ]; then
  connect_db "$SKILL" "$TASK" "$(build_payload INFO)"
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok kind="$KIND" file_id="$FILE_ID" -- "info report"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  # Preview by running the INFO branch (read-only) so the operator sees current sizing.
  connect_db "$SKILL" "$TASK" "$(build_payload INFO)" || true
  cat >&2 <<EOF
[dry-run] Would $OP $KIND file_id $FILE_ID via SQLcl (dba_ai_conn).
  resize -> grow-only to ${SIZE:-n/a}; autoextend -> mode=$AE_MODE next=${AE_NEXT:-n/a} max=${AE_MAX:-n/a}
  (Shrinking a datafile is NOT done here; that is T3 — see $RUNBOOK.)
Pass --execute to perform the change.
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop kind="$KIND" file_id="$FILE_ID" op="$OP" -- "preview only; --execute to act"
  exit "$EX_OK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok kind="$KIND" file_id="$FILE_ID" op="$OP" -- "applying $OP"
set +e
OUT="$(connect_db "$SKILL" "$TASK" "$(build_payload "$DF_OP")")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "$OP failed"
  exit "$rc"
fi
if printf '%s\n' "$OUT" | grep -qi '^NOOP:'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop kind="$KIND" file_id="$FILE_ID" op="$OP" -- "already at target; idempotent no-op"
  exit "$EX_OK"
fi

# Postcheck (resize): the file's size must now be >= requested.
if [ "$OP" = resize ]; then
  want_bytes="$(printf '%s' "$SIZE" | awk 'BEGIN{IGNORECASE=1} {n=$0; sub(/[KMGTkmgt]$/,"",n); u=toupper(substr($0,length($0),1)); m=(u=="K"?1024:u=="M"?1048576:u=="G"?1073741824:u=="T"?1099511627776:1); printf "%d", n*m}')"
  if ! postcheck "$SKILL" "$TASK" "$TIER" "file_id $FILE_ID >= $SIZE" \
       -- bash -c "connect_db '$SKILL' '$TASK' \"SELECT CASE WHEN bytes>=$want_bytes THEN 1 ELSE 0 END FROM $view WHERE file_id=$FILE_ID;\" | grep -q 1"; then
    exit "$EX_POSTCHECK"
  fi
fi

log_event "$SKILL" "$TASK" "$TIER" false ok kind="$KIND" file_id="$FILE_ID" op="$OP" -- "$OP complete"
exit "$EX_OK"
