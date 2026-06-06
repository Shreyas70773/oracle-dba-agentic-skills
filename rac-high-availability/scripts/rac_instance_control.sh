#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rac_instance_control.sh - Start / stop / check a single RAC database INSTANCE
# via Grid Infrastructure srvctl. Reversible by construction: a stopped instance
# is started again with the mirror command (the cluster keeps the resource
# definition; we only change runtime state). Sources the oracle-dba-common
# helpers; never reinvents connect/log/guard logic.
#
# Mechanism: "script" (host/OS). srvctl/crsctl are host binaries and CANNOT run
# through the SQLcl MCP server (restrict level 4 = no host commands). This is a
# candidate to later front a guarded "oracle-dba-ops" MCP.
#
# Subcommands:
#   status   (T1, OBSERVE)   srvctl status database -d <db> ; read-only, runs now.
#   start    (T2, REVERSIBLE) srvctl start instance -d <db> -i <inst>
#   stop     (T2, REVERSIBLE) srvctl stop  instance -d <db> -i <inst> [-o <stopopt>]
#
# Idempotency:
#   * start when the instance is already running  -> NOOP, exit 0.
#   * stop  when the instance is already down      -> NOOP, exit 0.
#
# Usage:
#   rac_instance_control.sh status -d ORCLCDB
#   rac_instance_control.sh start  -d ORCLCDB -i ORCLCDB1 [--execute]
#   rac_instance_control.sh stop   -d ORCLCDB -i ORCLCDB1 [-o immediate] [--execute]
#
# Secrets: none on argv. srvctl uses OS / Grid-owner authentication. Never pass creds.
# 19c & 23ai EE: srvctl instance syntax is identical.
#
# Exit codes: see _common conventions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
ODB_SRVCTL_BIN="${ODB_SRVCTL_BIN:-srvctl}"   # override with absolute path under $GRID_HOME/bin if not on PATH

DB=""
INST=""
STOPOPT="immediate"   # immediate|normal|transactional|abort - default graceful-ish

usage() {
  cat >&2 <<EOF
Usage: $0 <status|start|stop> -d <db_unique_name> [-i <instance_name>] [-o <stopopt>] [--dry-run|--execute]
  status   read-only cluster status of the database/instances (T1)
  start    start one instance (T2; --dry-run default, --execute to act)
  stop     stop  one instance (T2; --dry-run default, --execute to act)
  -d  database unique name (srvctl -d), e.g. ORCLCDB
  -i  instance name (srvctl -i), required for start/stop, e.g. ORCLCDB1
  -o  stop option for 'stop' (normal|immediate|transactional|abort); default immediate
      NOTE: 'abort' is a SHUTDOWN ABORT - it skips a clean shutdown and forces
      instance/crash recovery on the next start. Still reversible (start re-mounts/
      opens and recovers), but harder than the default 'immediate'; use deliberately.
EOF
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|start|stop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|start|stop)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    -d) DB="${2:?}"; shift 2 ;;
    -i) INST="${2:?}"; shift 2 ;;
    -o) STOPOPT="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Validate identifiers (no shell-metachar injection into srvctl).
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$'; }

if [ -z "$DB" ] || ! valid_ident "$DB"; then
  echo "ERROR: -d <db_unique_name> is required and must be a valid identifier." >&2
  log_event "$SKILL" "inst-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid -d"
  exit "$EX_USAGE"
fi

srvctl_present() { command -v "$ODB_SRVCTL_BIN" >/dev/null 2>&1; }

# Is the given instance currently running? Parses `srvctl status database`.
# Returns 0 (true) if running, 1 if not running / unknown.
instance_running() {
  local out
  set +e
  out="$("$ODB_SRVCTL_BIN" status database -d "$DB" 2>&1)"
  set -e
  printf '%s\n' "$out" | grep -Eiq "instance $INST is running"
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "srvctl status database -d $DB (read-only)"
  if ! srvctl_present; then
    log_event "$SKILL" "inst-status" "$TIER" false fail code="$EX_CONNECT" -- "srvctl '$ODB_SRVCTL_BIN' not found"
    exit "$EX_CONNECT"
  fi
  set +e
  "$ODB_SRVCTL_BIN" status database -d "$DB" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "inst-status" "$TIER" false fail code="$EX_GENERAL" db="$DB" -- "srvctl status failed (rc=$rc)"
    exit "$EX_GENERAL"
  fi
  log_event "$SKILL" "inst-status" "$TIER" false ok db="$DB" -- "instance status reported"
  exit "$EX_OK"
fi

# ============================ START / STOP (T2) ============================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$INST" ] || ! valid_ident "$INST"; then
  echo "ERROR: -i <instance_name> is required for '$SUBCMD' and must be a valid identifier." >&2
  log_event "$SKILL" "inst-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid -i"
  exit "$EX_USAGE"
fi

if ! srvctl_present; then
  log_event "$SKILL" "inst-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "srvctl '$ODB_SRVCTL_BIN' not found"
  exit "$EX_CONNECT"
fi

if [ "$SUBCMD" = "start" ]; then
  TASK="inst-start"
  print_banner "$TIER" "REVERSIBLE" "srvctl start instance -d $DB -i $INST ; --dry-run default, --execute to act"

  # Idempotency check first (read-only).
  if instance_running; then
    echo "[noop] instance $INST of $DB is already running." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" inst="$INST" -- "instance already running; nothing to do"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: $ODB_SRVCTL_BIN start instance -d $DB -i $INST -----" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" inst="$INST" -- "dry-run preview; --execute to start instance"
    exit "$EX_OK"
  fi

  set +e
  "$ODB_SRVCTL_BIN" start instance -d "$DB" -i "$INST" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" inst="$INST" -- "srvctl start instance failed (rc=$rc)"
    exit "$EX_GENERAL"
  fi

  # Postcheck: instance now reports running.
  verify_running() { instance_running; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "instance $INST running" -- verify_running; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false instance_started 1
  log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" inst="$INST" -- "instance started; reversible via 'stop'"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "stop" ]; then
  TASK="inst-stop"
  case "$STOPOPT" in
    normal|immediate|transactional|abort) : ;;
    *) echo "ERROR: -o '$STOPOPT' invalid (normal|immediate|transactional|abort)." >&2
       log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid stop option"
       exit "$EX_USAGE" ;;
  esac
  print_banner "$TIER" "REVERSIBLE" "srvctl stop instance -d $DB -i $INST -o $STOPOPT ; --dry-run default, --execute to act"
  if [ "$STOPOPT" = "abort" ]; then
    echo "WARNING: -o abort is a SHUTDOWN ABORT: no clean shutdown; the instance will undergo" >&2
    echo "         crash/instance recovery on the next start. Reversible, but harder than 'immediate'." >&2
  fi

  if ! instance_running; then
    echo "[noop] instance $INST of $DB is already stopped." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" inst="$INST" -- "instance already down; nothing to do"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run: $ODB_SRVCTL_BIN stop instance -d $DB -i $INST -o $STOPOPT -----" >&2
    echo "(reversible: restart with: $0 start -d $DB -i $INST --execute)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" inst="$INST" stopopt="$STOPOPT" -- "dry-run preview; --execute to stop instance"
    exit "$EX_OK"
  fi

  set +e
  "$ODB_SRVCTL_BIN" stop instance -d "$DB" -i "$INST" -o "$STOPOPT" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" inst="$INST" -- "srvctl stop instance failed (rc=$rc)"
    exit "$EX_GENERAL"
  fi

  verify_stopped() { ! instance_running; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "instance $INST stopped" -- verify_stopped; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false instance_stopped 1
  log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" inst="$INST" stopopt="$STOPOPT" -- "instance stopped; reversible via 'start'"
  exit "$EX_OK"
fi
