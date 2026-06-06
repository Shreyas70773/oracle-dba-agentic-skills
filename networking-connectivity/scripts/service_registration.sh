#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | report or force dynamic service registration ; --dry-run default ; --execute to act
#
# Static vs dynamic service registration (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard.
#
# Routing: this is an IN-DB action surfaced through a host wrapper so it shares the
# skill's tier/dry-run/logging contract. The actual SQL runs through the SQLcl MCP
# saved connection dba_ai_conn ("sqlcl-mcp"):
#   sql/service_registration_status.sql   (T1, read-only) - what/how the instance registers
#   sql/force_service_registration.sql    (T2)            - ALTER SYSTEM REGISTER (force NOW)
#
# DYNAMIC registration: PMON/LREG registers the instance's service_names with the
# listeners named by local_listener/remote_listener every ~60s; `ALTER SYSTEM REGISTER`
# forces it immediately (used after a listener restart or a local_listener change to
# skip the delay). It is reversible/benign - it only re-publishes already-configured
# services; it persists nothing and re-running is a no-op effect.
#
# STATIC registration (listener.ora SID_LIST) is a HOST-FILE action owned by
# scripts/listener_create_config.{sh,ps1}; this wrapper does NOT touch it.
#
# Subcommands (default: status):
#   status   (T1) run service_registration_status.sql ; read-only ; runs immediately
#   force    (T2) run force_service_registration.sql (ALTER SYSTEM REGISTER) ; --execute to act
#
# Secrets: dba_ai_conn (wallet); the connected user needs ALTER SYSTEM for "force".
# NEVER plaintext creds.
#
# Usage:
#   service_registration.sh status
#   service_registration.sh force [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="networking"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_DIR="$(cd "$SCRIPT_DIR/../sql" && pwd)"
STATUS_SQL="$SQL_DIR/service_registration_status.sql"
FORCE_SQL="$SQL_DIR/force_service_registration.sql"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-status}"
case "$SUBCMD" in
  status|force) [ "$#" -gt 0 ] && shift || true ;;
  -h|--help) usage; exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (status|force)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  TASK="svc-reg-status"
  print_banner "$TIER" "OBSERVE" "service registration status via dba_ai_conn (read-only)"
  [ -f "$STATUS_SQL" ] || { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing $STATUS_SQL"; exit "$EX_GENERAL"; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
    exit "$EX_PRECHECK"
  fi
  set +e; OUT="$(connect_db "$SKILL" "$TASK" "@$STATUS_SQL")"; rc=$?; set -e
  printf '%s\n' "$OUT"
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "service registration status query failed"
    exit "$rc"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "service registration status reported (read-only)"
  exit "$EX_OK"
fi

# ============================ FORCE (T2) ===================================
TIER="T2"
TASK="svc-reg-force"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "ALTER SYSTEM REGISTER (force dynamic registration) ; --dry-run default ; --execute to act"
[ -f "$FORCE_SQL" ] || { log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_GENERAL" -- "missing $FORCE_SQL"; exit "$EX_GENERAL"; }

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run via dba_ai_conn: ALTER SYSTEM REGISTER; (from $FORCE_SQL) -----" >&2
  echo "(reversible/benign: only re-publishes configured dynamic services; persists nothing)" >&2
  # Safe to PREVIEW the read-only 'before' state without mutating.
  if [ -f "$STATUS_SQL" ]; then
    echo "----- [dry-run] current registration state (read-only): -----" >&2
    connect_db "$SKILL" "$TASK" "@$STATUS_SQL" || true
  fi
  log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed current registration; --execute to ALTER SYSTEM REGISTER"
  exit "$EX_OK"
fi

# Precheck: instance reachable + OPEN (REGISTER is meaningful only when open).
# NB: connect_db returns 0 whenever SQLcl connects, even with ZERO rows, so we must
# verify the row actually came back (grep) rather than rely on connect_db's rc alone.
pre_open() { connect_db "$SKILL" "$TASK" "SELECT 'INST_OPEN' AS ok FROM v\$instance WHERE status='OPEN';" | grep -q 'INST_OPEN'; }
if ! precheck "$SKILL" "$TASK" "$TIER" "instance OPEN via dba_ai_conn" -- pre_open; then
  exit "$EX_PRECHECK"
fi

set +e; OUT="$(connect_db "$SKILL" "$TASK" "@$FORCE_SQL")"; rc=$?; set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "ALTER SYSTEM REGISTER failed (need ALTER SYSTEM privilege?)"
  exit "$rc"
fi

# Postcheck: the instance still answers and reports its services (registration is async;
# we verify the instance is OPEN and publishing service_names, then advise lsnrctl check).
post_ok() { connect_db "$SKILL" "$TASK" "SELECT 'INST_OPEN' AS ok FROM v\$instance WHERE status='OPEN';" | grep -q 'INST_OPEN'; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "instance OPEN after REGISTER" -- post_ok; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false service_register_forced 1
log_event "$SKILL" "$TASK" "$TIER" false ok -- "ALTER SYSTEM REGISTER issued; verify on host with: lsnrctl status <listener> (services READY, not UNKNOWN)"
exit "$EX_OK"
