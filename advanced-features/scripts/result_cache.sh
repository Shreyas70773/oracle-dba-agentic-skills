#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; configure=T2 (--dry-run default ; --execute to act)
#
# Result Cache configuration (L3). RESULT_CACHE_MODE, RESULT_CACHE_MAX_SIZE and
# RESULT_CACHE_MAX_RESULT are DYNAMIC (ALTER SYSTEM, no restart) and fully reversible
# by re-running with the previous values; MAX_SIZE=0 disables the cache. Server-side
# Result Cache is an EE feature on both 19c and 23ai.
#
# In multitenant, run in the intended PDB/CDB scope -- dba_ai_conn is bound to the
# correct container.
#
# Subcommands:
#   report                                          (T1) read-only config + hit/miss statistics
#   configure --mode MANUAL|FORCE --max-mb N [--max-result-pct P] [--scope BOTH|MEMORY|SPFILE]  (T2)
#
# Idempotent: configure only ALTERs parameters that differ from current; otherwise no-op.
#
# Usage:
#   result_cache.sh report
#   result_cache.sh configure --mode MANUAL --max-mb 64 --max-result-pct 5 --scope BOTH [--execute]
#   result_cache.sh configure --mode MANUAL --max-mb 0 [--execute]     # disable
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="advanced-features"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  report|configure) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected report|configure)." >&2; usage; exit "$EX_USAGE" ;;
esac

# ============================ REPORT (T1) =================================
if [ "$SUBCMD" = "report" ]; then
  TIER="T1"; TASK="result-cache-report-l1"
  SQL_FILE="$SQL_DIR/result_cache_report.sql"
  print_banner "$TIER" OBSERVE "read-only Result Cache config + statistics"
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
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "result cache report query failed"
    exit "$rc"
  fi
  printf '%s\n' "$REPORT"
  status="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL result_cache_status=\([^ ]*\).*/\1/p' | tail -1)"
  [ -n "${status:-}" ] && emit_metric "$SKILL" "$TASK" "$TIER" false result_cache_status "$status"
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "result cache report complete"
  exit "$EX_OK"
fi

# ============================ CONFIGURE (T2) ==============================
TIER="T2"; TASK="result-cache-configure"
SQL_FILE="$SQL_DIR/result_cache_configure.sql"

ORIG_ARGS=("$@")
RC_MODE=""; RC_MAX_MB=""; RC_MAX_RESULT="5"; RC_SCOPE="BOTH"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --mode)           RC_MODE="${2:?}"; shift 2 ;;
    --max-mb)         RC_MAX_MB="${2:?}"; shift 2 ;;
    --max-result-pct) RC_MAX_RESULT="${2:?}"; shift 2 ;;
    --scope)          RC_SCOPE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

RC_MODE_UC="$(printf '%s' "$RC_MODE" | tr '[:lower:]' '[:upper:]')"
RC_SCOPE_UC="$(printf '%s' "$RC_SCOPE" | tr '[:lower:]' '[:upper:]')"
case "$RC_MODE_UC" in MANUAL|FORCE) : ;; *) echo "ERROR: --mode must be MANUAL|FORCE." >&2; exit "$EX_USAGE" ;; esac
case "$RC_SCOPE_UC" in BOTH|MEMORY|SPFILE) : ;; *) echo "ERROR: --scope must be BOTH|MEMORY|SPFILE." >&2; exit "$EX_USAGE" ;; esac
# Numeric guards.
case "$RC_MAX_MB" in ''|*[!0-9]*) echo "ERROR: --max-mb must be a non-negative integer (MB)." >&2; exit "$EX_USAGE" ;; esac
case "$RC_MAX_RESULT" in ''|*[!0-9]*) echo "ERROR: --max-result-pct must be an integer." >&2; exit "$EX_USAGE" ;; esac

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "configure Result Cache (dynamic ALTER SYSTEM) ; --dry-run default ; --execute to act"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would set: result_cache_mode=$RC_MODE_UC, result_cache_max_size=${RC_MAX_MB}MB, result_cache_max_result=$RC_MAX_RESULT (SCOPE=$RC_SCOPE_UC) -----" >&2
  echo "(idempotent: only parameters that differ from current are ALTERed; matching values -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop mode="$RC_MODE_UC" max_mb="$RC_MAX_MB" -- "dry-run preview; --execute to configure result cache"
  exit "$EX_OK"
fi

# Precheck: parameters readable (instance reachable + EE feature present).
rc_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) FROM v\$parameter WHERE name IN ('result_cache_mode','result_cache_max_size');" \
    | grep -Eq '(^| )2( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "result cache parameters present" -- rc_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE RC_MODE=$RC_MODE_UC
DEFINE RC_MAX_MB=$RC_MAX_MB
DEFINE RC_MAX_RESULT=$RC_MAX_RESULT
DEFINE RC_SCOPE=$RC_SCOPE_UC
@$SQL_FILE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" mode="$RC_MODE_UC" -- "result cache configure failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the live mode now matches what we asked for.
rc_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT UPPER(value) FROM v\$parameter WHERE name='result_cache_mode';" \
    | grep -q "$RC_MODE_UC"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "result_cache_mode=$RC_MODE_UC" -- rc_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok mode="$RC_MODE_UC" max_mb="$RC_MAX_MB" scope="$RC_SCOPE_UC" -- "result cache configured"
exit "$EX_OK"
