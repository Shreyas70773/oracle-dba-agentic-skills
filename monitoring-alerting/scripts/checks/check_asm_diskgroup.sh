#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only ASM disk group space check (self-executes freely)
#
# L1 monitoring: "ASM disk group space monitoring". Runs sql/asm_diskgroup_usage.sql
# via the SQLcl saved connection dba_ai_conn (wallet-backed; point it at the +ASM
# instance or an ASM-scoped saved connection), emits metrics, and raises (non-fatal)
# findings for high usage / degraded disks. Read-only. Mechanism: sqlcl-mcp.
#
# If ASM is not visible from the connection (e.g. dba_ai_conn is a DB instance, not
# +ASM), the SQL reports asm_visible=0 and this script logs a NOTE and exits 0 —
# absence of ASM is not a failure. As a host-side fallback for OS-level collection,
# an operator can run `asmcmd lsdg` under the Grid Infrastructure owner; that host
# path would later be fronted by a future guarded host-level MCP (host commands
# cannot go through SQLcl MCP at restrict level 4).
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard / RAC).
#
# Usage:
#   check_asm_diskgroup.sh [--warn-pct N] [--crit-pct N] [--help]
#
# Exit codes: 0 ok, 2 usage, 3 precheck, 4 connect.

set -euo pipefail

SKILL="monitoring"
TASK="asm-diskgroup-l1"
TIER="T1"

. "$(dirname "$0")/../../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$(dirname "$0")/../../sql" && pwd)"
SQL_FILE="$SQL_DIR/asm_diskgroup_usage.sql"

WARN_PCT=80
CRIT_PCT=90

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--warn-pct N] [--crit-pct N]
  --warn-pct N   Warn when a disk group exceeds N% used (default $WARN_PCT).
  --crit-pct N   Critical when a disk group exceeds N% used (default $CRIT_PCT).
  --help         Show this help.
Read-only (T1). Uses SQLcl saved connection dba_ai_conn (point at +ASM). No creds on argv.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --warn-pct) WARN_PCT="${2:?value required}"; shift 2 ;;
    --crit-pct) CRIT_PCT="${2:?value required}"; shift 2 ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only ASM disk group usage report"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok warn_pct="$WARN_PCT" crit_pct="$CRIT_PCT" -- "collecting ASM disk group usage (read-only)"

set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "ASM disk group query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

visible="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL asm_visible=\([^ ]*\).*/\1/p' | tail -1)"
max_pct="$(printf '%s\n' "$REPORT"  | sed -n 's/.*KEYVAL asm_max_pct_used=\([^ ]*\).*/\1/p' | tail -1)"
dg_count="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL asm_diskgroup_count=\([^ ]*\).*/\1/p' | tail -1)"
not_mounted="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL asm_dg_not_mounted=\([^ ]*\).*/\1/p' | tail -1)"
degraded="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL asm_disks_degraded=\([^ ]*\).*/\1/p' | tail -1)"

if [ "${visible:-0}" != "1" ]; then
  emit_metric "$SKILL" "$TASK" "$TIER" false asm_visible 0
  log_event "$SKILL" "$TASK" "$TIER" false ok note=no_asm_visible -- "no ASM disk groups visible from dba_ai_conn (point at +ASM, or use asmcmd lsdg on host); not a failure"
  exit "$EX_OK"
fi

[ -n "${max_pct:-}" ]     && emit_metric "$SKILL" "$TASK" "$TIER" false asm_max_pct_used "$max_pct"
[ -n "${dg_count:-}" ]    && emit_metric "$SKILL" "$TASK" "$TIER" false asm_diskgroup_count "$dg_count"
[ -n "${degraded:-}" ]    && emit_metric "$SKILL" "$TASK" "$TIER" false asm_disks_degraded "$degraded"

_num() { case "${1:-}" in ''|NULL) return 1 ;; *[!0-9.]*) return 1 ;; *) return 0 ;; esac; }

findings=0
if _num "$max_pct" && awk "BEGIN{exit !($max_pct >= $CRIT_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=asm_critical pct_used="$max_pct" threshold="$CRIT_PCT" -- "ASM disk group at/over CRITICAL"
  findings=$((findings + 1))
elif _num "$max_pct" && awk "BEGIN{exit !($max_pct >= $WARN_PCT)}"; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=asm_warn pct_used="$max_pct" threshold="$WARN_PCT" -- "ASM disk group at/over WARN"
  findings=$((findings + 1))
fi
if _num "$degraded" && [ "${degraded%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=asm_disks_degraded count="$degraded" -- "ASM disks not CACHED/ONLINE/NORMAL"
  findings=$((findings + 1))
fi
if _num "$not_mounted" && [ "${not_mounted%.*}" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok finding=asm_dg_not_mounted count="$not_mounted" -- "ASM disk group(s) not mounted/connected"
  findings=$((findings + 1))
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "ASM disk group report complete WITH findings"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "ASM disk group report complete; no threshold findings"
fi

exit "$EX_OK"
