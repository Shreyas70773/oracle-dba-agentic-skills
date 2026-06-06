#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only split-brain / node-eviction evidence collector ; copies logs, changes nothing
#
# eviction_evidence.sh - Gathers the AUTHORITATIVE OS/GI evidence needed to do a
# root-cause analysis of a RAC node eviction or split-brain. It only COPIES /
# excerpts existing log files and runs read-only status commands; it never alters
# clusterware state. This is the OS half; sql/eviction_forensics.sql is the in-DB half.
#
# It packages, into one timestamped folder:
#   * ocssd.log / ocssd.trc      (CSS heartbeat decisions -> THE eviction verdict)
#   * crsd.log, alert<host>.log  (Clusterware alert + resource recovery)
#   * cssdagent / cssdmonitor    (reboot/kill decisions, oclskd)
#   * OS messages (/var/log/messages, journalctl) around the window
#   * crsctl/olsnodes status snapshot (current membership)
#   * a recommended grep of the classic eviction signatures
#
# Why a script and not SQLcl MCP: these are HOST files + GI tools (SQLcl MCP
# restrict 4 = no host commands). Mechanism "script". A guarded "oracle-dba-ops"
# MCP would later front it.
#
# Read-only: no --execute. Safe to re-run; each run makes a fresh timestamped bundle.
# Secrets: none. NEVER pass DB credentials.
#
# Usage:
#   eviction_evidence.sh [--out DIR] [--grid-base PATH] [--grid-home PATH] [--hours N]
#     --out DIR        bundle destination (default: canonical log dir)
#     --grid-base PATH ORACLE_BASE of GI (diag dest root); autodetected if omitted
#     --grid-home PATH GI ORACLE_HOME for crsctl/olsnodes
#     --hours N        OS-message lookback window in hours (default 6)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
TASK="eviction-evidence"
TIER="T1"

OUT_DIR=""
GRID_BASE="${GRID_BASE:-${ORACLE_BASE:-}}"
GRID_HOME="${GRID_HOME:-${ORACLE_HOME:-}}"
HOURS="6"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)       OUT_DIR="${2:?}"; shift 2 ;;
    --grid-base) GRID_BASE="${2:?}"; shift 2 ;;
    --grid-home) GRID_HOME="${2:?}"; shift 2 ;;
    --hours)     HOURS="${2:?}"; shift 2 ;;
    -h|--help)   sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "OBSERVE" "read-only eviction-evidence bundle (copies logs only)"

OUT_DIR="${OUT_DIR:-$ODB_LOG_ROOT/$SKILL}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
BUNDLE="$OUT_DIR/eviction_evidence_$STAMP"
mkdir -p "$BUNDLE" 2>/dev/null || true

HOST="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)"

find_bin() {
  local name="$1"
  if [ -n "$GRID_HOME" ] && [ -x "$GRID_HOME/bin/$name" ]; then printf '%s' "$GRID_HOME/bin/$name"; return 0; fi
  command -v "$name" 2>/dev/null || return 1
}
CRSCTL="$(find_bin crsctl || true)"
OLSNODES="$(find_bin olsnodes || true)"

# Autodetect GRID_BASE if not supplied: common is /u01/app/grid or /u01/app/oracle.
if [ -z "$GRID_BASE" ]; then
  for cand in /u01/app/grid /u01/app/oracle /opt/oracle /oracle; do
    [ -d "$cand/diag/crs" ] && { GRID_BASE="$cand"; break; }
  done
fi

# safe_copy_tail <src> <dest-name> : copy the last 50k lines if file exists (bounded).
safe_copy_tail() {
  local src="$1" name="$2"
  [ -f "$src" ] || return 0
  tail -n 50000 "$src" 2>/dev/null | _odb_redact > "$BUNDLE/$name" || true
  echo "collected: $src -> $name" >&2
}

# ---- GI clusterware logs (paths differ slightly by version; try the known trees) ----
# 19c & 23ai (ADR layout): $GRID_BASE/diag/crs/<host>/crs/trace/{ocssd,crsd,alert}.{log,trc}
if [ -n "$GRID_BASE" ]; then
  CRS_TRACE="$GRID_BASE/diag/crs/$HOST/crs/trace"
  safe_copy_tail "$CRS_TRACE/ocssd.trc"        "ocssd.trc"
  safe_copy_tail "$CRS_TRACE/ocssd.log"        "ocssd.log"
  safe_copy_tail "$CRS_TRACE/crsd.trc"         "crsd.trc"
  safe_copy_tail "$CRS_TRACE/alert.log"        "gi_alert.log"
  safe_copy_tail "$CRS_TRACE/cssdagent.trc"    "cssdagent.trc"
  safe_copy_tail "$CRS_TRACE/cssdmonitor.trc"  "cssdmonitor.trc"
  safe_copy_tail "$CRS_TRACE/ohasd.trc"        "ohasd.trc"
  # Older/alternate location (pre-ADR or relocated):
  safe_copy_tail "$GRID_BASE/crsdata/$HOST/output/cvutrace.log.0" "cvutrace.log"
fi

# ---- OS kernel / system messages (eviction often == reboot/hang) ----
if command -v journalctl >/dev/null 2>&1; then
  journalctl --since "-${HOURS} hour" 2>/dev/null | _odb_redact > "$BUNDLE/os_journal.txt" || true
  echo "collected: journalctl last ${HOURS}h -> os_journal.txt" >&2
fi
safe_copy_tail "/var/log/messages" "var_log_messages.txt"

# ---- Current membership snapshot (read-only) ----
{
  echo "## eviction-evidence membership snapshot @ $STAMP"
  echo "## host: $HOST  grid_home: ${GRID_HOME:-<unset>}  grid_base: ${GRID_BASE:-<unset>}"
  if [ -n "$CRSCTL" ]; then
    echo ""; echo "### crsctl check crs"; "$CRSCTL" check crs 2>&1 | _odb_redact
    echo ""; echo "### crsctl query css votedisk"; "$CRSCTL" query css votedisk 2>&1 | _odb_redact
    echo ""; echo "### crsctl status resource -t"; "$CRSCTL" status resource -t 2>&1 | _odb_redact
  fi
  [ -n "$OLSNODES" ] && { echo ""; echo "### olsnodes -n -i -s -t"; "$OLSNODES" -n -i -s -t 2>&1 | _odb_redact; }
} > "$BUNDLE/membership_snapshot.txt" 2>&1 || true

# ---- Eviction-signature grep across whatever we collected (no edits) ----
{
  echo "## Classic eviction / split-brain signatures found in the bundle:"
  echo "## (timestamps here are AUTHORITATIVE for the eviction decision)"
  echo ""
  grep -aHnE -i \
    'evict|reconfig|split.?brain|network heartbeat|disk heartbeat|missed checkin|member kill|clssnmPollingThread|clssgmDeadnode|reboot advisory|kill the node|ORA-29740|ORA-481|terminating the instance|removed from the cluster' \
    "$BUNDLE"/*.log "$BUNDLE"/*.trc "$BUNDLE"/*.txt 2>/dev/null | tail -n 400 || echo "(no signature lines matched in the collected excerpts)"
} > "$BUNDLE/SIGNATURES.txt" 2>&1 || true

# ---- Manifest ----
{
  echo "eviction-evidence bundle"
  echo "generated: $STAMP (UTC)"
  echo "host: $HOST"
  echo "files:"
  ls -1 "$BUNDLE" 2>/dev/null | sed 's/^/  - /'
  echo ""
  echo "RCA HINT: open ocssd.log/ocssd.trc and find the *first* of:"
  echo "  - 'network heartbeat' loss  -> private interconnect / NIC / switch fault"
  echo "  - 'disk heartbeat' / votedisk timeout -> SAN / multipath / voting disk I/O"
  echo "  - 'missed checkin'          -> node hang / CPU starvation / swap / VM stun"
  echo "Then correlate to sql/eviction_forensics.sql (in-DB reconfiguration timeline)."
} > "$BUNDLE/MANIFEST.txt"

echo "Eviction-evidence bundle written to: $BUNDLE" >&2
emit_metric "$SKILL" "$TASK" "$TIER" false eviction_bundle_written 1
log_event "$SKILL" "$TASK" "$TIER" false ok bundle="$BUNDLE" -- "read-only eviction evidence collected"
exit "$EX_OK"
