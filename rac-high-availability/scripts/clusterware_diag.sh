#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Grid Infrastructure / Clusterware status collector ; no changes
#
# clusterware_diag.sh - One-shot, read-only health snapshot of the Oracle Grid
# Infrastructure (Clusterware) stack for RAC troubleshooting. Runs a battery of
# crsctl/srvctl/olsnodes/ocrcheck/cluvfy STATUS commands (no mutating verbs) and
# writes a timestamped report. This is the OS/host half of clusterware
# troubleshooting; the in-DB half is sql/cluster_status.sql (via dba_ai_conn).
#
# Why a script and not SQLcl MCP: the GI stack (crsctl, srvctl, olsnodes, ocrcheck,
# crsctl query css votedisk) is a HOST-level toolset. SQLcl MCP restrict level 4
# permits no host commands, so this MUST run as a guarded .sh/.ps1 (mechanism
# "script"). A future "oracle-dba-ops" guarded MCP would front exactly these.
#
# Read-only by construction: every command below is a *status/query/check* verb.
# There is no --execute path because nothing here mutates state. Safe to re-run.
#
# Secrets: none needed. crsctl/srvctl use OS authentication (run as the GI owner
# or root where noted). NEVER pass DB credentials here.
#
# 19c & 23ai: same crsctl/srvctl surface; minor output deltas noted in version-notes.md.
#
# Usage:
#   clusterware_diag.sh [--out DIR] [--grid-home PATH]
#     --out DIR        directory for the snapshot file (default: canonical log dir)
#     --grid-home PATH ORACLE_HOME of Grid Infrastructure (default: $ORACLE_HOME or autodetect)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
TASK="clusterware-diag"
TIER="T1"

OUT_DIR=""
GRID_HOME="${GRID_HOME:-${ORACLE_HOME:-}}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)       OUT_DIR="${2:?}"; shift 2 ;;
    --grid-home) GRID_HOME="${2:?}"; shift 2 ;;
    -h|--help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "OBSERVE" "read-only Clusterware status snapshot (no changes)"

# Resolve a sane output location (idempotent: create-if-missing).
OUT_DIR="${OUT_DIR:-$ODB_LOG_ROOT/$SKILL}"
mkdir -p "$OUT_DIR" 2>/dev/null || true
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
REPORT="$OUT_DIR/clusterware_diag_$STAMP.txt"

# Locate crsctl/srvctl. Prefer GRID_HOME/bin, then PATH.
find_bin() {
  local name="$1"
  if [ -n "$GRID_HOME" ] && [ -x "$GRID_HOME/bin/$name" ]; then
    printf '%s' "$GRID_HOME/bin/$name"; return 0
  fi
  command -v "$name" 2>/dev/null || return 1
}

CRSCTL="$(find_bin crsctl || true)"
SRVCTL="$(find_bin srvctl || true)"
OLSNODES="$(find_bin olsnodes || true)"
OCRCHECK="$(find_bin ocrcheck || true)"
CLUVFY="$(find_bin cluvfy || true)"

if [ -z "$CRSCTL" ]; then
  echo "ERROR: crsctl not found (set --grid-home or ORACLE_HOME). This host may not run Grid Infrastructure." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "crsctl not found; not a GI host or wrong GRID_HOME"
  exit "$EX_PRECHECK"
fi

# run_section <title> <command...> : runs a read-only command, captures into REPORT.
# Never fails the whole run; a missing/erroring command is recorded and we continue,
# because a partial snapshot is still useful for troubleshooting.
run_section() {
  local title="$1"; shift
  {
    echo ""
    echo "=================================================================="
    echo "## $title"
    echo "## cmd: $*"
    echo "=================================================================="
  } >> "$REPORT"
  set +e
  "$@" 2>&1 | _odb_redact >> "$REPORT"
  local rc=${PIPESTATUS[0]}
  set -e
  echo "## (exit=$rc)" >> "$REPORT"
  return 0
}

{
  echo "Oracle Clusterware diagnostic snapshot"
  echo "generated: $STAMP (UTC)"
  echo "host: $(hostname 2>/dev/null || echo unknown)"
  echo "grid_home: ${GRID_HOME:-<unset>}"
} > "$REPORT"

# ---- Cluster-wide CRS state ------------------------------------------------
run_section "CRS stack status (this node)"            "$CRSCTL" check crs
run_section "Cluster-wide CRS check"                  "$CRSCTL" check cluster
run_section "CRS active + software version"           "$CRSCTL" query crs activeversion
run_section "CRS softwareversion"                     "$CRSCTL" query crs softwareversion
run_section "CSS vote disk(s)"                        "$CRSCTL" query css votedisk

# ---- Resource state (the most-used troubleshooting view) -------------------
run_section "All cluster resources (-t)"              "$CRSCTL" status resource -t
run_section "Cluster resources init -t (ohasd local)" "$CRSCTL" status resource -t -init

# ---- Node membership -------------------------------------------------------
[ -n "$OLSNODES" ] && run_section "Cluster nodes (olsnodes -n -i -s -t)" "$OLSNODES" -n -i -s -t

# ---- OCR health ------------------------------------------------------------
# ocrcheck logical corruption check needs root for full detail; status/summary is
# readable by the GI owner. We run the non-privileged form (safe, read-only).
[ -n "$OCRCHECK" ] && run_section "OCR check (summary)" "$OCRCHECK"

# ---- srvctl topology (databases / services / listeners / scan) -------------
if [ -n "$SRVCTL" ]; then
  run_section "srvctl status scan"          "$SRVCTL" status scan
  run_section "srvctl status scan_listener" "$SRVCTL" status scan_listener
  run_section "srvctl status nodeapps"      "$SRVCTL" status nodeapps
  run_section "srvctl status asm -detail"   "$SRVCTL" status asm -detail
  # Per-database status: enumerate, then status each (read-only).
  set +e
  DBS="$("$SRVCTL" config database 2>/dev/null)"
  set -e
  if [ -n "$DBS" ]; then
    echo "$DBS" | while IFS= read -r db; do
      [ -n "$db" ] || continue
      run_section "srvctl status database -d $db" "$SRVCTL" status database -d "$db"
      run_section "srvctl status service -d $db"  "$SRVCTL" status service  -d "$db"
    done
  fi
fi

# ---- Optional cluvfy post-check (read-only health stage) -------------------
# cluvfy is purely diagnostic; only run if present to avoid long runs by default.
if [ -n "$CLUVFY" ]; then
  run_section "cluvfy comp healthcheck (summary)" "$CLUVFY" comp healthcheck -collect cluster -bestpractice || true
fi

echo "" >> "$REPORT"
echo "## snapshot complete" >> "$REPORT"

echo "Clusterware snapshot written to: $REPORT" >&2
emit_metric "$SKILL" "$TASK" "$TIER" false clusterware_snapshot_written 1
log_event "$SKILL" "$TASK" "$TIER" false ok report="$REPORT" -- "read-only clusterware diagnostic snapshot collected"
exit "$EX_OK"
