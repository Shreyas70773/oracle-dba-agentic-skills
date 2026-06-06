#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Exadata storage-cell status via cellcli/dcli (no mutation)
#
# cell_status.sh - Read-only storage-cell management VISIBILITY for Exadata. Runs the
# safe, LIST-only cellcli verbs across one or all cells (via dcli when a cell group
# file is present) to surface cell/celldisk/griddisk/flashcache/flashlog health and any
# alerts. It performs NO mutation: it never CREATE/ALTER/DROP anything on a cell. The
# destructive cell-management actions (drop/recreate griddisks, resize, flashcache
# create, firmware) are TIER 3 and live in references/runbooks.md#cell-management.
#
# Mechanism: script (host). cellcli/dcli are OS binaries on the storage cells / compute
# nodes that SQLcl MCP cannot run (restrict level 4). A future guarded "oracle-dba-ops"
# MCP can front these LIST verbs as read-only T1 tools.
#
# Idempotent: read-only by nature; re-running just re-reports. Safe to schedule.
#
# Usage:
#   cell_status.sh [--cell-group <file>] [--cell <host>] [--detail] [--help]
#     --cell-group <file>  dcli group file of cell hostnames (default: auto-detect
#                          /opt/oracle.SupportTools/onecommand/cell_group if present).
#     --cell <host>        run against a single cell host (mutually exclusive with group).
#     --detail             use LIST ... DETAIL for fuller attribute dumps.
#
# Env (never credentials; cellcli/dcli use key-based SSH set up out of band):
#   ODB_CELLCLI_BIN   path to cellcli (default: cellcli on PATH; used for a local cell)
#   ODB_DCLI_BIN      path to dcli    (default: dcli on PATH; used for multi-cell)
#   ODB_CELL_GROUP    default cell group file
#
# Exit: 0 ok/noop, 2 usage. A cell ALERT or a non-NORMAL griddisk is a FINDING (logged),
# not a script failure (T1 surfaces; it does not act). If no cellcli/dcli is reachable
# (e.g. running off-cluster) it logs noop and exits 0 — pair with sql/ for in-DB signal.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="cell-status-l3"
TIER="T1"

CELLCLI_BIN="${ODB_CELLCLI_BIN:-cellcli}"
DCLI_BIN="${ODB_DCLI_BIN:-dcli}"
CELL_GROUP="${ODB_CELL_GROUP:-}"
CELL_HOST=""
DETAIL=0

usage() { sed -n '2,32p' "$0" >&2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cell-group) CELL_GROUP="${2:?value required}"; shift 2 ;;
    --cell)       CELL_HOST="${2:?value required}"; shift 2 ;;
    --detail)     DETAIL=1; shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only cellcli/dcli storage-cell status (no mutation)"

# Auto-detect a cell group file if neither --cell nor --cell-group given.
if [ -z "$CELL_HOST" ] && [ -z "$CELL_GROUP" ]; then
  for f in /opt/oracle.SupportTools/onecommand/cell_group /etc/cell_group; do
    [ -f "$f" ] && { CELL_GROUP="$f"; break; }
  done
fi

DET=""
[ "$DETAIL" -eq 1 ] && DET=" DETAIL"

# The READ-ONLY cellcli verbs we run. LIST only — never CREATE/ALTER/DROP.
read -r -d '' CELL_VERBS <<EOF || true
LIST CELL ATTRIBUTES name,status,cellsrvStatus,msStatus,rsStatus${DET}
LIST CELLDISK ATTRIBUTES name,status,disktype,errorCount${DET}
LIST GRIDDISK ATTRIBUTES name,status,asmmodestatus,asmdeactivationoutcome${DET}
LIST PHYSICALDISK ATTRIBUTES name,status,physicalSerial,errorCount WHERE status != 'normal'
LIST FLASHCACHE ATTRIBUTES name,status,size,degradedCelldisks${DET}
LIST FLASHLOG ATTRIBUTES name,status,size${DET}
LIST IORMPLAN ATTRIBUTES name,catPlan,dbPlan,status${DET}
LIST ALERTHISTORY ATTRIBUTES name,severity,alertMessage,examinedBy WHERE severity = 'critical' AND examinedBy = ''
EOF

# Decide runner: dcli for a group, cellcli for a single/local cell.
RUNNER=""
if [ -n "$CELL_GROUP" ] && [ -f "$CELL_GROUP" ] && command -v "$DCLI_BIN" >/dev/null 2>&1; then
  RUNNER="dcli"
elif command -v "$CELLCLI_BIN" >/dev/null 2>&1; then
  RUNNER="cellcli"
fi

if [ -z "$RUNNER" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false noop -- "no reachable cellcli/dcli (off-cluster?); skipping host cell status. Use sql/exadata_health_summary.sql for in-DB signal."
  exit "$EX_OK"
fi

run_verb() {
  # $1 = a single cellcli verb line. NEVER include credentials.
  local verb="$1" rc=0
  if [ "$RUNNER" = "dcli" ]; then
    set +e; "$DCLI_BIN" -g "$CELL_GROUP" cellcli -e "$verb" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
  else
    local args=()
    [ -n "$CELL_HOST" ] && args=(-h "$CELL_HOST")
    set +e; "$CELLCLI_BIN" "${args[@]}" -e "$verb" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
  fi
  return "$rc"
}

log_event "$SKILL" "$TASK" "$TIER" false ok runner="$RUNNER" group="${CELL_GROUP:-none}" cell="${CELL_HOST:-all}" -- "collecting read-only cell status"

findings=0
ALERTS_OUT=""
GRIDDISK_OUT=""
while IFS= read -r verb; do
  [ -z "$verb" ] && continue
  echo "===== cellcli: $verb ====="
  OUT="$(run_verb "$verb" || true)"
  printf '%s\n' "$OUT"
  case "$verb" in
    *ALERTHISTORY*)  ALERTS_OUT="$OUT" ;;
    *GRIDDISK*)      GRIDDISK_OUT="$OUT" ;;
  esac
done <<< "$CELL_VERBS"

# Findings (surfaced, non-fatal): unexamined critical alerts, non-NORMAL griddisks.
if [ -n "$ALERTS_OUT" ] && printf '%s' "$ALERTS_OUT" | grep -qi 'critical'; then
  n="$(printf '%s\n' "$ALERTS_OUT" | grep -ci 'critical' || true)"
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=unexamined_critical_alerts count="$n" -- "critical cell alerts not yet examined; investigate"
  findings=$((findings + 1))
fi
if [ -n "$GRIDDISK_OUT" ] && printf '%s' "$GRIDDISK_OUT" | grep -Eqi 'OFFLINE|SYNCING|inactive'; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=griddisk_not_normal -- "one or more griddisks not ONLINE/active; check ASM rebalance / cell health"
  findings=$((findings + 1))
fi

emit_metric "$SKILL" "$TASK" "$TIER" false cell_status_findings "$findings"
if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "cell status report complete WITH findings (review above); mutation is T3 #cell-management"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "cell status report complete; no findings"
fi
exit "$EX_OK"
