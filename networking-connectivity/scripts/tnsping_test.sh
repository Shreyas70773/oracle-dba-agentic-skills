#!/usr/bin/env bash
# TIER: T1 | OBSERVE | tnsping + optional connect smoke test (read-only)
#
# Connectivity test for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Host operation -> mechanism "script" (tnsping is not available through SQLcl MCP).
# Read-only: it only probes reachability/resolution; it changes nothing -> T1, self-exec.
#
# Layered probe (each layer localises the failure):
#   1. tnsping <alias>        -> is the listener endpoint reachable & is the alias resolvable?
#   2. (optional) TCP reach   -> can we open the host:port at all (firewall/route)?
#   3. (optional) DB connect  -> does a real login through dba_ai_conn succeed (auth + service)?
#
# The DB-connect layer goes through the sanctioned, wallet-backed saved connection
# `dba_ai_conn` via connect_db (NEVER plaintext creds). The tnsping/TCP layers need no
# credentials at all. Use this as the first responder for ORA-12541 (no listener),
# ORA-12514/12505 (service/SID unknown), ORA-12170 (timeout), TNS-03505 (cannot resolve).
#
# Usage:
#   tnsping_test.sh --alias ORCLPDB1 [--count 3]
#   tnsping_test.sh --alias ORCLPDB1 --tcp           # also TCP-probe the resolved host:port
#   tnsping_test.sh --connect                        # also DB smoke-test via dba_ai_conn
#   tnsping_test.sh --alias ORCLPDB1 --tcp --connect
#
# Exit codes: see _common conventions (0 = all requested probes passed).

set -euo pipefail

SKILL="networking"
TASK="tnsping"
TIER="T1"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ALIAS=""
COUNT="3"
DO_TCP="no"
DO_CONNECT="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --alias)   ALIAS="${2:?}"; shift 2 ;;
    --count)   COUNT="${2:?}"; shift 2 ;;
    --tcp)     DO_TCP="yes"; shift ;;
    --connect) DO_CONNECT="yes"; shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Guard against secret-looking / injection-prone alias values.
if [ -n "$ALIAS" ] && ! printf '%s' "$ALIAS" | grep -Eq '^[A-Za-z0-9_.$#-]{1,128}$'; then
  echo "ERROR: --alias '$ALIAS' looks invalid (or contains forbidden characters)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid alias"
  exit "$EX_USAGE"
fi
if [ -z "$ALIAS" ] && [ "$DO_CONNECT" != "yes" ]; then
  echo "ERROR: provide --alias for tnsping, and/or --connect for a DB smoke test." >&2
  usage; exit "$EX_USAGE"
fi

print_banner "$TIER" "OBSERVE" "tnsping/TCP/connect probe (read-only)"

OVERALL_RC=0

# ---- Layer 1: tnsping (alias resolution + listener reachability) ----
if [ -n "$ALIAS" ]; then
  if ! command -v tnsping >/dev/null 2>&1; then
    echo "WARN: tnsping not on PATH (set ORACLE_HOME/bin); skipping tnsping layer." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" alias="$ALIAS" -- "tnsping binary not found"
    OVERALL_RC="$EX_GENERAL"
  else
    echo "----- tnsping $ALIAS ($COUNT) -----" >&2
    set +e
    TP_OUT="$(tnsping "$ALIAS" "$COUNT" 2>&1)"
    TP_RC=$?
    set -e
    printf '%s\n' "$TP_OUT"
    if [ "$TP_RC" -eq 0 ] && printf '%s' "$TP_OUT" | grep -q 'OK'; then
      EST="$(printf '%s' "$TP_OUT" | grep -Eo 'OK \([0-9]+ msec\)' | head -1 || true)"
      emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 1
      log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" result="${EST:-OK}" -- "tnsping resolved and reached the listener"
    else
      emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 0
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" alias="$ALIAS" -- "tnsping failed (alias unresolved or listener unreachable)"
      OVERALL_RC="$EX_GENERAL"
    fi

    # ---- Layer 2: optional raw TCP probe to the resolved HOST/PORT ----
    if [ "$DO_TCP" = "yes" ]; then
      HOST="$(printf '%s' "$TP_OUT" | grep -Eoi 'HOST=[^)]+' | head -1 | cut -d= -f2 || true)"
      PORT="$(printf '%s' "$TP_OUT" | grep -Eoi 'PORT=[0-9]+' | head -1 | cut -d= -f2 || true)"
      if [ -n "$HOST" ] && [ -n "$PORT" ]; then
        echo "----- TCP probe ${HOST}:${PORT} -----" >&2
        set +e
        timeout 5 bash -c ">/dev/tcp/$HOST/$PORT" 2>/dev/null
        TCP_RC=$?
        set -e
        if [ "$TCP_RC" -eq 0 ]; then
          log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" host="$HOST" port="$PORT" -- "TCP endpoint reachable"
        else
          log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" alias="$ALIAS" host="$HOST" port="$PORT" -- "TCP endpoint NOT reachable (firewall/route/listener down)"
          OVERALL_RC="$EX_GENERAL"
        fi
      else
        echo "WARN: could not parse HOST/PORT from tnsping output for the TCP probe." >&2
      fi
    fi
  fi
fi

# ---- Layer 3: optional DB connect smoke test via dba_ai_conn (wallet) ----
if [ "$DO_CONNECT" = "yes" ]; then
  echo "----- DB connect smoke test via dba_ai_conn -----" >&2
  if connect_db "$SKILL" "$TASK" "SELECT 'CONNECT_OK ' || instance_name AS probe FROM v\$instance;" | grep -q 'CONNECT_OK'; then
    emit_metric "$SKILL" "$TASK" "$TIER" false db_connect_ok 1
    log_event "$SKILL" "$TASK" "$TIER" false ok conn="dba_ai_conn" -- "DB connect succeeded (auth + service resolution OK)"
  else
    emit_metric "$SKILL" "$TASK" "$TIER" false db_connect_ok 0
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" conn="dba_ai_conn" -- "DB connect FAILED (see connection_diagnose.sh for ORA-12xxx triage)"
    [ "$OVERALL_RC" -eq 0 ] && OVERALL_RC="$EX_CONNECT"
  fi
fi

if [ "$OVERALL_RC" -eq 0 ]; then
  echo "All requested connectivity probes passed." >&2
fi
exit "$OVERALL_RC"
