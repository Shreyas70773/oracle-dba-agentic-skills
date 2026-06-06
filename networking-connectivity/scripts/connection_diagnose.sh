#!/usr/bin/env bash
# TIER: T1 | OBSERVE | layered ORA-12xxx connection-error triage (read-only)
#
# Connection error diagnosis (L2 task, T1 because it only OBSERVES) for Oracle 19c &
# 23ai, EE, single_instance / Data Guard. Host operation -> mechanism "script"
# (lsnrctl/tnsping are not reachable through SQLcl MCP); the in-DB layer runs the
# sql/connection_diagnostics.sql via the wallet-backed saved connection dba_ai_conn.
#
# It localises the most common client-side ORA-12xxx failures by probing each layer
# of the stack from the outside in and correlating with the in-database facts:
#
#   ORA-12541  TNS: no listener              -> listener down / wrong host:port
#   ORA-12560  TNS: protocol adapter error   -> local SID/ORACLE_HOME/service down (Windows svc)
#   ORA-12514  listener does not know SERVICE -> dynamic registration missing/stale
#   ORA-12505  listener does not know SID     -> static SID missing
#   ORA-12516/12519/12520  no handler         -> processes/sessions saturated / not READY
#   ORA-12170  TNS: connect timeout           -> firewall / route / slow DNS / SQLNET timeout
#   TNS-03505  failed to resolve name         -> alias not in tnsnames / wrong naming method
#
# Layers (each is read-only and never mutates):
#   1. tnsping <alias>                 alias resolution + listener reachability
#   2. lsnrctl status [<listener>]     what the listener advertises (READY vs UNKNOWN)
#   3. raw TCP to resolved host:port   firewall/route isolation (optional --tcp)
#   4. in-DB facts via dba_ai_conn     service_names / instance_name / resource limits / blocked services
#
# Secrets: none for layers 1-3; layer 4 uses dba_ai_conn (wallet). NEVER plaintext.
#
# Usage:
#   connection_diagnose.sh --alias ORCLPDB1
#   connection_diagnose.sh --alias ORCLPDB1 --listener LISTENER --tcp
#   connection_diagnose.sh --alias ORCLPDB1 --no-indb       # skip the SQLcl layer
#
# Exit codes: see _common conventions. A diagnosis run that finds a problem still
# returns 0 (it is a report); only an internal error (bad args, missing SQL) is non-zero.

set -euo pipefail

SKILL="networking"
TASK="conn-diag"
TIER="T1"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_FILE="$(cd "$SCRIPT_DIR/../sql" && pwd)/connection_diagnostics.sql"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

ALIAS=""
LSNR="${ODB_LISTENER:-LISTENER}"
DO_TCP="no"
DO_INDB="yes"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --alias)     ALIAS="${2:?}"; shift 2 ;;
    --listener)  LSNR="${2:?}"; shift 2 ;;
    --tcp)       DO_TCP="yes"; shift ;;
    --no-indb)   DO_INDB="no"; shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate alias / listener (block injection-prone or secret-looking values).
if [ -n "$ALIAS" ] && ! printf '%s' "$ALIAS" | grep -Eq '^[A-Za-z0-9_.$#-]{1,128}$'; then
  echo "ERROR: --alias '$ALIAS' looks invalid." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid alias"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$LSNR" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,62}$'; then
  echo "ERROR: --listener '$LSNR' is not a valid listener name." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_USAGE" -- "invalid listener name"
  exit "$EX_USAGE"
fi

print_banner "$TIER" "OBSERVE" "layered ORA-12xxx triage (read-only)"
findings=0

# ---- Layer 1: tnsping (alias resolution + listener reachability) ----
TP_OUT=""
if [ -n "$ALIAS" ]; then
  if command -v tnsping >/dev/null 2>&1; then
    echo "===== Layer 1: tnsping $ALIAS =====" >&2
    set +e; TP_OUT="$(tnsping "$ALIAS" 2>&1)"; TP_RC=$?; set -e
    printf '%s\n' "$TP_OUT"
    if [ "$TP_RC" -eq 0 ] && printf '%s' "$TP_OUT" | grep -q 'OK'; then
      emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 1
      log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" -- "tnsping resolved and reached the listener"
    else
      emit_metric "$SKILL" "$TASK" "$TIER" false tnsping_ok 0
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=tnsping_failed alias="$ALIAS" -- "tnsping failed: alias unresolved (TNS-03505) or listener unreachable (ORA-12541/12170)"
      findings=$((findings + 1))
    fi
  else
    echo "WARN: tnsping not on PATH (set ORACLE_HOME/bin); skipping Layer 1." >&2
  fi
fi

# ---- Layer 2: lsnrctl status (what does the listener advertise?) ----
if command -v lsnrctl >/dev/null 2>&1; then
  echo "===== Layer 2: lsnrctl status $LSNR =====" >&2
  set +e; LS_OUT="$(lsnrctl status "$LSNR" 2>&1)"; LS_RC=$?; set -e
  printf '%s\n' "$LS_OUT"
  if [ "$LS_RC" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false ok finding=listener_down listener="$LSNR" -- "listener '$LSNR' not answering (ORA-12541): start it (listener_restart.sh)"
    findings=$((findings + 1))
  else
    # If the alias names a service, see whether the listener reports it READY.
    if [ -n "$ALIAS" ] && ! printf '%s' "$LS_OUT" | grep -Eiq "Service \"|Instance \""; then
      echo "(note: listener up but advertises no services - dynamic registration may be missing)" >&2
    fi
    if printf '%s' "$LS_OUT" | grep -Eiq 'status UNKNOWN'; then
      echo "(note: a service shows UNKNOWN -> STATIC registration; PMON has not (dynamically) registered it)" >&2
    fi
    log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LSNR" -- "listener status captured"
  fi
else
  echo "WARN: lsnrctl not on PATH; skipping Layer 2." >&2
fi

# ---- Layer 3: optional raw TCP probe to the resolved HOST/PORT ----
if [ "$DO_TCP" = "yes" ] && [ -n "$TP_OUT" ]; then
  HOST="$(printf '%s' "$TP_OUT" | grep -Eoi 'HOST[ ]*=[ ]*[^)]+' | head -1 | sed -E 's/.*=[ ]*//' || true)"
  PORT="$(printf '%s' "$TP_OUT" | grep -Eoi 'PORT[ ]*=[ ]*[0-9]+' | head -1 | grep -Eo '[0-9]+' || true)"
  if [ -n "$HOST" ] && [ -n "$PORT" ]; then
    echo "===== Layer 3: TCP probe ${HOST}:${PORT} =====" >&2
    set +e; timeout 5 bash -c ">/dev/tcp/$HOST/$PORT" 2>/dev/null; TCP_RC=$?; set -e
    if [ "$TCP_RC" -eq 0 ]; then
      log_event "$SKILL" "$TASK" "$TIER" false ok host="$HOST" port="$PORT" -- "TCP endpoint reachable"
    else
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=tcp_unreachable host="$HOST" port="$PORT" -- "TCP endpoint NOT reachable (firewall/route/ORA-12170)"
      findings=$((findings + 1))
    fi
  else
    echo "WARN: could not parse HOST/PORT from tnsping output for the TCP probe." >&2
  fi
fi

# ---- Layer 4: in-DB facts via dba_ai_conn (the script proves DB reachability) ----
if [ "$DO_INDB" = "yes" ]; then
  if [ ! -f "$SQL_FILE" ]; then
    echo "WARN: $SQL_FILE missing; skipping in-DB layer." >&2
  else
    echo "===== Layer 4: in-DB diagnostics via dba_ai_conn =====" >&2
    set +e
    INDB="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
    rc=$?
    set -e
    printf '%s\n' "$INDB"
    # Treat a non-zero rc OR an ORA-/SP2- in the captured output as a DB-side finding
    # (SQLcl can print an error yet still exit 0); mirrors the PowerShell pair.
    if [ "$rc" -ne 0 ] || printf '%s' "$INDB" | grep -Eq 'ORA-|SP2-'; then
      log_event "$SKILL" "$TASK" "$TIER" false ok finding=db_unreachable conn="dba_ai_conn" -- "dba_ai_conn could not query the DB (auth/service/listener side) - correlate with Layers 1-3"
      findings=$((findings + 1))
    else
      log_event "$SKILL" "$TASK" "$TIER" false ok conn="dba_ai_conn" -- "in-DB connection diagnostics collected"
    fi
  fi
fi

if [ "$findings" -gt 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false ok findings="$findings" -- "connection diagnosis complete WITH findings (review notes above; see references/runbooks.md for deep cases)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok findings=0 -- "connection diagnosis complete; no obvious failures at any layer"
fi
exit "$EX_OK"
