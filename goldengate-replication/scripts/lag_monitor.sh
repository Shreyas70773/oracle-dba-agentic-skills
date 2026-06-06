#!/usr/bin/env bash
# TIER: T1 | OBSERVE | read-only replication lag (ggsci LAG + heartbeat/DB latency)
#
# End-to-end GoldenGate replication-lag monitoring for OGG 19c & 21c+ (Classic ggsci or
# Microservices adminclient) against Oracle DB 19c & 23ai, EE, single_instance / DG.
#
# What it does (READ-ONLY):
#   * Runs "LAG EXTRACT *" / "LAG REPLICAT *" (and "INFO ALL" for the at-checkpoint lag)
#     to capture true host-side lag per process.
#   * Runs sql/replication_lag.sql via dba_ai_conn for the in-DB view: GG_LAG heartbeat
#     lag, Integrated apply latency, capture latency.
#   * Compares the worst observed lag to --warn / --crit thresholds and emits metrics +
#     a severity outcome the alert layer can act on. (It still exits 0 — observation
#     never fails the run; severity travels in the metric / log line.)
#
# Host LAG commands cannot go through the SQLcl MCP server (restrict level 4 = no host
# commands); they run here. The in-DB portion goes through dba_ai_conn (wallet).
#
# Credentials: ggsci/adminclient via the GG credential store; SQLcl via dba_ai_conn.
# No passwords on any CLI. No plaintext.
#
# Usage:
#   lag_monitor.sh [--gg-home DIR] [--mode classic|micro] [--deployment NAME]
#                  [--warn SEC] [--crit SEC] [--no-db] [--db-only] [-h|--help]
#
# Options:
#   --warn SEC    warn threshold seconds (default 60)
#   --crit SEC    critical threshold seconds (default 300)
#   --no-db       host LAG only (skip in-DB heartbeat/latency)
#   --db-only     in-DB only (skip ggsci/adminclient)
#   (other options as in process_monitor.sh)
#
# Exit codes: see _common conventions (0 ok, 2 usage, 4 connect/tool-missing).

set -euo pipefail

SKILL="goldengate"
TASK="lag-monitor"
TIER="T1"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

GG_HOME="${OGG_HOME:-${GG_HOME:-}}"
MODE="auto"
DEPLOYMENT=""
WARN_SEC="60"
CRIT_SEC="300"
DO_DB="yes"
DB_ONLY="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --gg-home)    GG_HOME="${2:?}"; shift 2 ;;
    --mode)       MODE="${2:?}"; shift 2 ;;
    --deployment) DEPLOYMENT="${2:?}"; shift 2 ;;
    --warn)       WARN_SEC="${2:?}"; shift 2 ;;
    --crit)       CRIT_SEC="${2:?}"; shift 2 ;;
    --no-db)      DO_DB="no"; shift ;;
    --db-only)    DB_ONLY="yes"; shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Numeric thresholds only.
case "$WARN_SEC$CRIT_SEC" in
  *[!0-9]*) echo "ERROR: --warn/--crit must be integers (seconds)." >&2
            log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "non-numeric threshold"
            exit "$EX_USAGE" ;;
esac

print_banner "$TIER" "OBSERVE" "replication lag (read-only)"

if ! _odb_assert_no_plaintext_secret "$GG_HOME" "$DEPLOYMENT"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

GG_CLI=""; GG_CLI_KIND=""
detect_cli() {
  [ "$DB_ONLY" = "yes" ] && return 0
  if [ "$MODE" = "classic" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/ggsci" ]; then GG_CLI="$GG_HOME/ggsci"; GG_CLI_KIND="classic"; return 0; fi
    command -v ggsci >/dev/null 2>&1 && { GG_CLI="$(command -v ggsci)"; GG_CLI_KIND="classic"; return 0; }
  fi
  if [ "$MODE" = "micro" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/bin/adminclient" ]; then GG_CLI="$GG_HOME/bin/adminclient"; GG_CLI_KIND="micro"; return 0; fi
    command -v adminclient >/dev/null 2>&1 && { GG_CLI="$(command -v adminclient)"; GG_CLI_KIND="micro"; return 0; }
  fi
  return 1
}

run_gg_lag() {
  local cmds="LAG EXTRACT *
LAG REPLICAT *
INFO ALL"
  if [ "$GG_CLI_KIND" = "classic" ]; then
    ( cd "$(dirname "$GG_CLI")" && printf '%s\nEXIT\n' "$cmds" | "./$(basename "$GG_CLI")" ) 2>&1 | _odb_redact
  else
    local connect="CONNECT https://localhost AS ggadmin"
    [ -n "$DEPLOYMENT" ] && connect="$connect DEPLOYMENT $DEPLOYMENT"
    printf '%s\n%s\nEXIT\n' "$connect" "$cmds" | "$GG_CLI" 2>&1 | _odb_redact
  fi
}

# Parse "LAG ... HH:MM:SS" style output into a max-seconds figure (best-effort).
max_lag_seconds_from() {
  # reads ggsci LAG output on stdin; prints the largest HH:MM:SS converted to seconds.
  awk '
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[0-9]{1,3}:[0-9]{2}:[0-9]{2}$/) {
          split($i, t, ":");
          s = t[1]*3600 + t[2]*60 + t[3];
          if (s > max) max = s;
        }
      }
    }
    END { print (max+0) }
  '
}

HOST_MAX_LAG="0"

if [ "$DB_ONLY" != "yes" ]; then
  if ! detect_cli; then
    echo "ERROR: could not locate ggsci/adminclient (set --gg-home or \$OGG_HOME, or use --db-only)." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "GoldenGate CLI not found"
    exit "$EX_CONNECT"
  fi
  echo "----- GoldenGate $GG_CLI_KIND LAG report -----" >&2
  GG_OUT="$(run_gg_lag || true)"
  printf '%s\n' "$GG_OUT"
  HOST_MAX_LAG="$(printf '%s\n' "$GG_OUT" | max_lag_seconds_from)"
  emit_metric "$SKILL" "$TASK" "$TIER" false host_max_lag_sec "$HOST_MAX_LAG"
fi

if [ "$DO_DB" = "yes" ]; then
  if command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
    echo "----- in-DB lag (replication_lag.sql via dba_ai_conn) -----" >&2
    connect_db "$SKILL" "$TASK" \
      "DEFINE LAG_WARN_SEC=$WARN_SEC
DEFINE LAG_CRIT_SEC=$CRIT_SEC
@$SQL_DIR/replication_lag.sql" || {
        log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "in-DB replication_lag.sql failed"
        [ "$DB_ONLY" = "yes" ] && exit "$EX_CONNECT"
      }
  else
    echo "NOTE: sqlcl not on PATH; skipping in-DB lag." >&2
    [ "$DB_ONLY" = "yes" ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "sqlcl missing for --db-only"; exit "$EX_CONNECT"; }
  fi
fi

# Severity from the worst host-side lag we could quantify.
SEV="ok"
if [ "$HOST_MAX_LAG" -ge "$CRIT_SEC" ] 2>/dev/null; then SEV="critical"
elif [ "$HOST_MAX_LAG" -ge "$WARN_SEC" ] 2>/dev/null; then SEV="warning"; fi
emit_metric "$SKILL" "$TASK" "$TIER" false lag_severity_numeric "$([ "$SEV" = critical ] && echo 2 || { [ "$SEV" = warning ] && echo 1 || echo 0; })"
log_event "$SKILL" "$TASK" "$TIER" false ok host_max_lag_sec="$HOST_MAX_LAG" warn="$WARN_SEC" crit="$CRIT_SEC" severity="$SEV" -- "lag monitor reported"
exit "$EX_OK"
