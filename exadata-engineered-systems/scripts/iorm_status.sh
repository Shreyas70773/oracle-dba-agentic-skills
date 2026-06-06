#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only IO Resource Manager (IORM) visibility — cell-side + in-DB
#
# iorm_status.sh - Read-only IORM picture across BOTH layers:
#   1) inter-database / category IORM plan -> lives on the storage CELLS. Read with
#      `cellcli -e LIST IORMPLAN DETAIL` (and metric current LIST METRICCURRENT for
#      IORM_DB/IORM_CATEGORY). Host-side; SQLcl MCP cannot reach it.
#   2) intra-database DBRM consumer-group plan -> lives in the DB; read via SQLcl saved
#      connection dba_ai_conn with sql/iorm_status.sql.
# This wrapper reports both and changes NOTHING. Configuring the cell IORMPLAN
# (ALTER IORMPLAN) is TIER 3 -> references/runbooks.md#iorm-config. Activating an
# in-DB DBRM plan is the separate T2 dbrm_plan_apply.sh.
#
# Mechanism: script (host) for cellcli/dcli; sqlcl-mcp for the in-DB half.
# Idempotent: read-only; safe to schedule.
#
# Usage:
#   iorm_status.sh [--cell-group <file>] [--cell <host>] [--skip-cell] [--skip-indb] [--help]
#
# Env (never credentials):
#   ODB_CELLCLI_BIN / ODB_DCLI_BIN / ODB_CELL_GROUP
#
# Exit: 0 ok/noop, 2 usage, 4 connect (in-DB half).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="iorm-status-l3"
TIER="T1"
SQL_DIR="$(cd "$SCRIPT_DIR/../sql" && pwd)"
SQL_FILE="$SQL_DIR/iorm_status.sql"

CELLCLI_BIN="${ODB_CELLCLI_BIN:-cellcli}"
DCLI_BIN="${ODB_DCLI_BIN:-dcli}"
CELL_GROUP="${ODB_CELL_GROUP:-}"
CELL_HOST=""
SKIP_CELL=0
SKIP_INDB=0

usage() { sed -n '2,26p' "$0" >&2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --cell-group) CELL_GROUP="${2:?value required}"; shift 2 ;;
    --cell)       CELL_HOST="${2:?value required}"; shift 2 ;;
    --skip-cell)  SKIP_CELL=1; shift ;;
    --skip-indb)  SKIP_INDB=1; shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only IORM visibility (cell IORMPLAN + in-DB DBRM)"

# ---- Cell-side IORM plan (read-only) ----
if [ "$SKIP_CELL" -eq 0 ]; then
  if [ -z "$CELL_HOST" ] && [ -z "$CELL_GROUP" ]; then
    for f in /opt/oracle.SupportTools/onecommand/cell_group /etc/cell_group; do
      [ -f "$f" ] && { CELL_GROUP="$f"; break; }
    done
  fi

  RUNNER=""
  if [ -n "$CELL_GROUP" ] && [ -f "$CELL_GROUP" ] && command -v "$DCLI_BIN" >/dev/null 2>&1; then
    RUNNER="dcli"
  elif command -v "$CELLCLI_BIN" >/dev/null 2>&1; then
    RUNNER="cellcli"
  fi

  if [ -z "$RUNNER" ]; then
    log_event "$SKILL" "$TASK" "$TIER" false noop -- "no reachable cellcli/dcli (off-cluster?); skipping cell IORMPLAN, in-DB DBRM only"
  else
    run_verb() {
      local verb="$1" rc=0
      if [ "$RUNNER" = "dcli" ]; then
        set +e; "$DCLI_BIN" -g "$CELL_GROUP" cellcli -e "$verb" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
      else
        local args=(); [ -n "$CELL_HOST" ] && args=(-h "$CELL_HOST")
        set +e; "$CELLCLI_BIN" "${args[@]}" -e "$verb" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
      fi
      return "$rc"
    }
    log_event "$SKILL" "$TASK" "$TIER" false ok runner="$RUNNER" -- "reading cell IORMPLAN (read-only)"
    echo "===== cellcli: LIST IORMPLAN DETAIL ====="
    run_verb "LIST IORMPLAN DETAIL" || true
    echo "===== cellcli: LIST METRICCURRENT WHERE objectType = 'IORM_DATABASE' ====="
    run_verb "LIST METRICCURRENT ATTRIBUTES name,metricObjectName,metricValue WHERE objectType = 'IORM_DATABASE'" || true
  fi
fi

# ---- In-DB DBRM plan (read-only via dba_ai_conn) ----
if [ "$SKIP_INDB" -eq 0 ]; then
  if [ ! -f "$SQL_FILE" ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
    exit "$EX_GENERAL"
  fi
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
       -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  set +e
  REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "in-DB DBRM/IORM summary failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  for k in active_top_plan consumer_groups_active; do
    v="$(printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $k=\([^ ]*\).*/\1/p" | tail -1)"
    [ -n "${v:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false "$k" "$v"
  done
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "IORM visibility complete (cell IORMPLAN config is T3 #iorm-config; in-DB DBRM activate is T2 dbrm_plan_apply)"
exit "$EX_OK"
