#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only Extract/Replicat process status (ggsci INFO ALL + DB view)
#
# GoldenGate Extract / Replicat / Distribution-path process monitoring for
# Oracle GoldenGate 19c & 21c+ (Classic ggsci OR Microservices adminclient) against
# Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
#
# What it does (READ-ONLY — never starts/stops/alters anything):
#   * Runs the GoldenGate command-line "INFO ALL" (and per-group INFO/STATS heads) to
#     report every Extract/Replicat/Distribution process and its run status + lag.
#   * Cross-checks the IN-DATABASE view via sql/process_status.sql through dba_ai_conn
#     (Integrated Extract/Replicat surface in DBA_CAPTURE / DBA_APPLY / V$GOLDENGATE_*).
#   * Emits machine-parseable metrics (abended/stopped counts) for alerting.
#
# Host commands (ggsci/adminclient) CANNOT go through the SQLcl MCP server (restrict
# level 4 = no host commands); they run here as a host script. A future guarded
# "oracle-dba-ops" MCP would front exactly this kind of host call.
#
# Why T1: pure observation. No flags change anything; safe to run on a schedule.
#
# Credentials: ggsci/adminclient authenticate to GoldenGate via the credential store
# (USERIDALIAS / wallet) configured in the GG home — NEVER a password on the CLI.
# In-DB checks use the wallet-backed SQLcl saved connection dba_ai_conn.
#
# Usage:
#   process_monitor.sh [--gg-home DIR] [--mode classic|micro] [--deployment NAME]
#                      [--group NAME] [--no-db] [--db-only] [-h|--help]
#
# Options:
#   --gg-home DIR     GoldenGate home (else $OGG_HOME / $GG_HOME). Classic: contains ggsci.
#   --mode            classic (ggsci) | micro (adminclient). Default: auto-detect.
#   --deployment NAME Microservices deployment name (micro mode; for adminclient CONNECT).
#   --group NAME      Restrict per-group detail to this Extract/Replicat (default: all).
#   --no-db           Skip the in-DB cross-check (host-only report).
#   --db-only         Skip ggsci/adminclient; only run the in-DB process_status.sql.
#   -h | --help
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/tool-missing).

set -euo pipefail

SKILL="goldengate"
TASK="process-monitor"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; }

GG_HOME="${OGG_HOME:-${GG_HOME:-}}"
MODE="auto"
DEPLOYMENT=""
GROUP=""
DO_DB="yes"
DB_ONLY="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --gg-home)    GG_HOME="${2:?}"; shift 2 ;;
    --mode)       MODE="${2:?}"; shift 2 ;;
    --deployment) DEPLOYMENT="${2:?}"; shift 2 ;;
    --group)      GROUP="${2:?}"; shift 2 ;;
    --no-db)      DO_DB="no"; shift ;;
    --db-only)    DB_ONLY="yes"; shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "OBSERVE" "Extract/Replicat status (read-only)"

# Guard: GG home path must not smuggle credentials.
if ! _odb_assert_no_plaintext_secret "$GG_HOME" "$DEPLOYMENT" "$GROUP"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

# ---- locate the GoldenGate CLI (ggsci classic or adminclient micro) ----
GG_CLI=""
GG_CLI_KIND=""
detect_cli() {
  if [ "$DB_ONLY" = "yes" ]; then return 0; fi
  if [ "$MODE" = "classic" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/ggsci" ]; then
      GG_CLI="$GG_HOME/ggsci"; GG_CLI_KIND="classic"; return 0
    fi
    if command -v ggsci >/dev/null 2>&1; then
      GG_CLI="$(command -v ggsci)"; GG_CLI_KIND="classic"; return 0
    fi
  fi
  if [ "$MODE" = "micro" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/bin/adminclient" ]; then
      GG_CLI="$GG_HOME/bin/adminclient"; GG_CLI_KIND="micro"; return 0
    fi
    if command -v adminclient >/dev/null 2>&1; then
      GG_CLI="$(command -v adminclient)"; GG_CLI_KIND="micro"; return 0
    fi
  fi
  return 1
}

# ---- run the GG CLI "INFO ALL" report (read-only) ----
run_gg_report() {
  local cmds
  if [ "$GG_CLI_KIND" = "classic" ]; then
    # ggsci reads commands on stdin. INFO ALL + lag + (optional) per-group detail.
    cmds="INFO ALL
LAG EXTRACT *
LAG REPLICAT *"
    if [ -n "$GROUP" ]; then
      cmds="$cmds
INFO $GROUP DETAIL
STATS $GROUP TOTALSONLY *"
    fi
    cmds="$cmds
EXIT"
    ( cd "$(dirname "$GG_CLI")" && printf '%s\n' "$cmds" | "./$(basename "$GG_CLI")" ) 2>&1 | _odb_redact
  else
    # adminclient (Microservices). CONNECT uses the wallet/credential store alias;
    # operator pre-seeds it (no password here). Deployment optional.
    local connect="CONNECT https://localhost AS ggadmin"
    [ -n "$DEPLOYMENT" ] && connect="$connect DEPLOYMENT $DEPLOYMENT"
    cmds="$connect
INFO ALL
LAG EXTRACT *
LAG REPLICAT *"
    [ -n "$GROUP" ] && cmds="$cmds
INFO $GROUP DETAIL"
    cmds="$cmds
EXIT"
    printf '%s\n' "$cmds" | "$GG_CLI" 2>&1 | _odb_redact
  fi
}

ABENDED=0
STOPPED=0

if [ "$DB_ONLY" != "yes" ]; then
  if ! detect_cli; then
    echo "ERROR: could not locate ggsci/adminclient (set --gg-home or \$OGG_HOME, or use --db-only)." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "GoldenGate CLI not found"
    exit "$EX_CONNECT"
  fi
  echo "----- GoldenGate $GG_CLI_KIND report ($GG_CLI) -----" >&2
  GG_OUT="$(run_gg_report || true)"
  printf '%s\n' "$GG_OUT"
  # Parse INFO ALL status column for alert metrics (case-insensitive).
  ABENDED="$(printf '%s\n' "$GG_OUT" | grep -ciE 'ABENDED'  || true)"
  STOPPED="$(printf '%s\n' "$GG_OUT" | grep -ciE '(^|[[:space:]])STOPPED([[:space:]]|$)' || true)"
  emit_metric "$SKILL" "$TASK" "$TIER" false gg_abended "$ABENDED"
  emit_metric "$SKILL" "$TASK" "$TIER" false gg_stopped "$STOPPED"
fi

# ---- in-DB cross-check (Integrated Extract/Replicat dictionary view) ----
if [ "$DO_DB" = "yes" ]; then
  if command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    echo "----- in-DB GoldenGate dictionary (process_status.sql via dba_ai_conn) -----" >&2
    if ! connect_db "$SKILL" "$TASK" "@$SQL_DIR/process_status.sql"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "in-DB process_status.sql failed"
      # Non-fatal for a monitor if the host report already succeeded; only fail when DB-only.
      [ "$DB_ONLY" = "yes" ] && exit "$EX_CONNECT"
    fi
  else
    echo "NOTE: sqlcl not on PATH; skipping in-DB cross-check." >&2
    [ "$DB_ONLY" = "yes" ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl missing for --db-only"; exit "$EX_CONNECT"; }
  fi
fi

# Overall outcome: ok always (read-only); abended/stopped reported as metrics so the
# caller/alert layer decides severity. We still surface a non-noisy summary line.
if [ "$ABENDED" -gt 0 ] 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false ok abended="$ABENDED" stopped="$STOPPED" -- "process monitor: ABENDED processes present — investigate"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok abended="$ABENDED" stopped="$STOPPED" -- "process monitor reported"
fi
exit "$EX_OK"
