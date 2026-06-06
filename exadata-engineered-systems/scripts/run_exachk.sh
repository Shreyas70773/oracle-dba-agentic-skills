#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Exadata health check (exachk via AHF) + in-DB summary
#
# run_exachk.sh - Execute the Exadata health check (Oracle AHF / exachk) and pair it
# with the read-only in-DB summary (sql/exadata_health_summary.sql via dba_ai_conn).
# exachk is a READ-ONLY assessment tool: it inspects configuration/best-practices and
# writes an HTML/zip report; it does NOT change the system. Self-executes freely (T1).
#
# Mechanism: script (host) for exachk/ahfctl (these are OS binaries SQLcl MCP cannot
# run at restrict level 4); plus sqlcl-mcp for the in-DB summary. A future custom
# "oracle-dba-ops" MCP can front this as a guarded read-only tool.
#
# Idempotent: read-only. Re-running just produces a new timestamped report. If a run
# is already in progress (lock present) it no-ops rather than launching a second.
#
# Usage:
#   run_exachk.sh [--profile <name>] [--silent] [--output-dir <dir>] [--skip-indb] [--help]
#     --profile      exachk profile (e.g. exadata, storage, switch). Default: exadata.
#     --output-dir   where exachk writes its report. Default: $ODB_EXACHK_OUTDIR or
#                    /var/log/oracle-dba/exadata/exachk.
#     --silent       pass -s/-silent to exachk (no interactive prompts).
#     --skip-indb    skip the SQLcl in-DB summary (host report only).
#
# Env (never credentials):
#   ODB_AHFCTL_BIN   path to ahfctl   (default: ahfctl on PATH)
#   ODB_EXACHK_BIN   path to exachk   (default: exachk on PATH; ahfctl preferred)
#   ODB_EXACHK_OUTDIR  default output dir
#
# Exit: 0 ok/noop, 2 usage, 4 connect (in-DB summary). A failing best-practice in the
# exachk report is a FINDING, not a script failure (T1 surfaces; it does not act).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="exadata"
TASK="exachk-health-l2"
TIER="T1"
SQL_DIR="$(cd "$SCRIPT_DIR/../sql" && pwd)"
SQL_FILE="$SQL_DIR/exadata_health_summary.sql"

AHFCTL_BIN="${ODB_AHFCTL_BIN:-ahfctl}"
EXACHK_BIN="${ODB_EXACHK_BIN:-exachk}"
OUTDIR="${ODB_EXACHK_OUTDIR:-/var/log/oracle-dba/exadata/exachk}"
PROFILE="exadata"
SILENT=0
SKIP_INDB=0

usage() { sed -n '2,30p' "$0" >&2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --profile)    PROFILE="${2:?value required}"; shift 2 ;;
    --output-dir) OUTDIR="${2:?value required}"; shift 2 ;;
    --silent)     SILENT=1; shift ;;
    --skip-indb)  SKIP_INDB=1; shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" OBSERVE "read-only Exadata exachk health check + in-DB summary"

mkdir -p "$OUTDIR" 2>/dev/null || true
LOCK="$OUTDIR/.exachk.running"

# Idempotency: if a run is already in progress, no-op cleanly.
if [ -f "$LOCK" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false noop -- "exachk run already in progress (lock $LOCK); skipping"
  exit "$EX_OK"
fi

# Resolve which health-check binary to call. Prefer ahfctl (modern AHF), fall back to exachk.
RUNNER=""
if command -v "$AHFCTL_BIN" >/dev/null 2>&1; then
  RUNNER="ahfctl"
elif command -v "$EXACHK_BIN" >/dev/null 2>&1; then
  RUNNER="exachk"
fi

run_health_check() {
  # Build read-only arg list. NEVER include credentials (exachk uses OS/wallet auth).
  local rc=0
  : > "$LOCK"
  # shellcheck disable=SC2064
  trap "rm -f '$LOCK'" EXIT
  if [ "$RUNNER" = "ahfctl" ]; then
    local args=(analysis --type exachk --output "$OUTDIR")
    [ "$SILENT" -eq 1 ] && args+=(-s)
    log_event "$SKILL" "$TASK" "$TIER" false ok runner=ahfctl profile="$PROFILE" outdir="$OUTDIR" -- "launching ahfctl exachk analysis (read-only)"
    set +e; "$AHFCTL_BIN" "${args[@]}" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
  elif [ "$RUNNER" = "exachk" ]; then
    local args=(-o "$OUTDIR")
    [ "$SILENT" -eq 1 ] && args+=(-s)
    [ -n "$PROFILE" ] && args+=(-profile "$PROFILE")
    log_event "$SKILL" "$TASK" "$TIER" false ok runner=exachk profile="$PROFILE" outdir="$OUTDIR" -- "launching exachk (read-only)"
    set +e; "$EXACHK_BIN" "${args[@]}" 2>&1 | _odb_redact; rc=${PIPESTATUS[0]}; set -e
  fi
  rm -f "$LOCK"; trap - EXIT
  return "$rc"
}

if [ -z "$RUNNER" ]; then
  # Neither binary present (e.g. running off-cluster). Do not fail hard: log and continue
  # to the in-DB summary so the operator still gets useful read-only signal.
  log_event "$SKILL" "$TASK" "$TIER" false noop -- "neither ahfctl nor exachk found on PATH; skipping host health check, running in-DB summary only"
else
  if run_health_check; then
    # Surface the newest report artifact path for the operator.
    NEWEST="$(ls -t "$OUTDIR"/*.zip "$OUTDIR"/*.html 2>/dev/null | head -1 || true)"
    [ -n "$NEWEST" ] && log_event "$SKILL" "$TASK" "$TIER" false ok report="$NEWEST" -- "exachk report produced"
    emit_metric "$SKILL" "$TASK" "$TIER" false exachk_runs 1
  else
    # A non-zero exachk exit usually means findings exist; report, do not crash (T1).
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=exachk_nonzero_exit -- "exachk returned non-zero (findings likely); review the report in $OUTDIR"
  fi
fi

# In-DB read-only summary via the saved connection (wallet-backed).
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
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "in-DB Exadata summary failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  # promote a couple of headline metrics if present
  for k in cell_count asm_dg_max_pct_used asm_disks_not_normal asm_rebalance_active; do
    v="$(printf '%s\n' "$REPORT" | sed -n "s/.*KEYVAL $k=\([^ ]*\).*/\1/p" | tail -1)"
    [ -n "${v:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false "$k" "$v"
  done
fi

log_event "$SKILL" "$TASK" "$TIER" false ok -- "exachk health check + in-DB summary complete"
exit "$EX_OK"
