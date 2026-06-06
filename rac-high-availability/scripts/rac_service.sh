#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# rac_service.sh - Create and manage cluster-managed database SERVICES via Grid
# Infrastructure srvctl. Reversible: every create is undone by a remove, every
# start by a stop. Sources oracle-dba-common helpers; never reinvents guards.
#
# Mechanism: "script" (host/OS). srvctl is a host binary -> CANNOT run through the
# SQLcl MCP server (restrict level 4). Candidate for a future guarded
# "oracle-dba-ops" MCP. In-DB attribute TUNING (CLB/RLB/FAN) is a separate concern:
# see lb_config.sh and sql/service_set_lb_attrs.sql.
#
# Subcommands (all -d <db_unique_name> -s <service_name>):
#   status   (T1, OBSERVE) srvctl status/config service ; read-only.
#   add      (T2) srvctl add service ... ; define a new service. Idempotent: if the
#            service already exists -> NOOP.
#   start    (T2) srvctl start service ; idempotent (running -> NOOP).
#   stop     (T2) srvctl stop  service ; idempotent (stopped -> NOOP).
#   modify   (T2) srvctl modify service ... ; change preferred/available instances.
#   remove   (T2) srvctl remove service ; needs --confirm-remove on --execute
#            (clients using the service WILL lose it). Idempotent: absent -> NOOP.
#   relocate (T2) srvctl relocate service ; move from one instance to another.
#
# Placement flags for add/modify:
#   --preferred "INST1,INST2"   preferred instance list
#   --available "INST3"         available (failover) instance list
#   --cardinality UNIFORM|SINGLETON   (policy-managed; optional)
#
# Usage examples:
#   rac_service.sh status -d ORCLCDB -s OLTP_SVC
#   rac_service.sh add    -d ORCLCDB -s OLTP_SVC --preferred "ORCLCDB1" --available "ORCLCDB2" [--execute]
#   rac_service.sh start  -d ORCLCDB -s OLTP_SVC [--execute]
#   rac_service.sh relocate -d ORCLCDB -s OLTP_SVC --old ORCLCDB1 --new ORCLCDB2 [--execute]
#   rac_service.sh remove -d ORCLCDB -s OLTP_SVC --confirm-remove [--execute]
#
# Secrets: none. srvctl uses OS/Grid-owner auth. 19c & 23ai EE: srvctl service syntax identical.
# Exit codes: see _common conventions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="rac"
ODB_SRVCTL_BIN="${ODB_SRVCTL_BIN:-srvctl}"

DB=""
SVC=""
PREFERRED=""
AVAILABLE=""
CARDINALITY=""
OLD_INST=""
NEW_INST=""
CONFIRM_REMOVE="no"

usage() {
  cat >&2 <<EOF
Usage: $0 <status|add|start|stop|modify|remove|relocate> -d <db> -s <service> [opts] [--dry-run|--execute]
  --preferred "I1,I2"  preferred instances (add/modify)
  --available "I3"     available/failover instances (add/modify)
  --cardinality U|S    UNIFORM|SINGLETON for policy-managed (optional)
  --old I --new I      source/target instance for relocate
  --confirm-remove     extra confirmation required for 'remove' under --execute
EOF
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|add|start|stop|modify|remove|relocate) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD'." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    -d) DB="${2:?}"; shift 2 ;;
    -s) SVC="${2:?}"; shift 2 ;;
    --preferred) PREFERRED="${2:?}"; shift 2 ;;
    --available) AVAILABLE="${2:?}"; shift 2 ;;
    --cardinality) CARDINALITY="${2:?}"; shift 2 ;;
    --old) OLD_INST="${2:?}"; shift 2 ;;
    --new) NEW_INST="${2:?}"; shift 2 ;;
    --confirm-remove) CONFIRM_REMOVE="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}$'; }
# instance lists: comma-separated identifiers only.
valid_inst_list() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#.-]{0,63}(,[A-Za-z][A-Za-z0-9_$#.-]{0,63})*$'; }

if [ -z "$DB" ] || ! valid_ident "$DB"; then
  echo "ERROR: -d <db_unique_name> required and must be valid." >&2
  log_event "$SKILL" "svc-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid -d"
  exit "$EX_USAGE"
fi
if [ -z "$SVC" ] || ! valid_ident "$SVC"; then
  echo "ERROR: -s <service_name> required and must be valid." >&2
  log_event "$SKILL" "svc-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing/invalid -s"
  exit "$EX_USAGE"
fi

srvctl_present() { command -v "$ODB_SRVCTL_BIN" >/dev/null 2>&1; }
if ! srvctl_present; then
  log_event "$SKILL" "svc-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_CONNECT" -- "srvctl '$ODB_SRVCTL_BIN' not found"
  exit "$EX_CONNECT"
fi

# Does the service already exist? (srvctl config service returns non-zero if absent.)
service_exists() {
  set +e
  "$ODB_SRVCTL_BIN" config service -d "$DB" -s "$SVC" >/dev/null 2>&1
  local rc=$?
  set -e
  return "$rc"
}
# Is the service currently running on at least one instance?
service_running() {
  local out
  set +e
  out="$("$ODB_SRVCTL_BIN" status service -d "$DB" -s "$SVC" 2>&1)"
  set -e
  printf '%s\n' "$out" | grep -Eiq "is running"
}

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "srvctl status/config service -d $DB -s $SVC (read-only)"
  set +e
  echo "----- srvctl config service -----" >&2
  "$ODB_SRVCTL_BIN" config service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
  echo "----- srvctl status service -----" >&2
  "$ODB_SRVCTL_BIN" status service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
  rc=${PIPESTATUS[0]}
  set -e
  log_event "$SKILL" "svc-status" "$TIER" false ok db="$DB" svc="$SVC" -- "service status reported"
  exit "$EX_OK"
fi

# ============================ T2 actions ===================================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

build_add_modify_flags() {
  local flags=""
  [ -n "$PREFERRED" ] && flags="$flags -preferred $PREFERRED"
  [ -n "$AVAILABLE" ] && flags="$flags -available $AVAILABLE"
  [ -n "$CARDINALITY" ] && flags="$flags -cardinality $CARDINALITY"
  printf '%s' "$flags"
}

case "$SUBCMD" in
  add)
    TASK="svc-add"
    print_banner "$TIER" "REVERSIBLE" "srvctl add service ; --dry-run default, --execute to act (undo: remove)"
    [ -n "$PREFERRED" ] && ! valid_inst_list "$PREFERRED" && { echo "ERROR: --preferred list invalid." >&2; exit "$EX_USAGE"; }
    [ -n "$AVAILABLE" ] && ! valid_inst_list "$AVAILABLE" && { echo "ERROR: --available list invalid." >&2; exit "$EX_USAGE"; }
    if service_exists; then
      echo "[noop] service $SVC already exists on $DB." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" svc="$SVC" -- "service already defined; nothing to do"
      exit "$EX_OK"
    fi
    FLAGS="$(build_add_modify_flags)"
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN add service -d $DB -s $SVC$FLAGS -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute to add service"
      exit "$EX_OK"
    fi
    set +e
    # shellcheck disable=SC2086
    "$ODB_SRVCTL_BIN" add service -d "$DB" -s "$SVC" $FLAGS 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl add service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_added() { service_exists; }
    postcheck "$SKILL" "$TASK" "$TIER" "service $SVC defined" -- verify_added || exit "$EX_POSTCHECK"
    emit_metric "$SKILL" "$TASK" "$TIER" false service_added 1
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" -- "service added (not yet started); undo via remove"
    exit "$EX_OK"
    ;;

  start)
    TASK="svc-start"
    print_banner "$TIER" "REVERSIBLE" "srvctl start service ; --dry-run default, --execute to act (undo: stop)"
    service_exists || { echo "ERROR: service $SVC not defined; add it first." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "service not defined"; exit "$EX_PRECHECK"; }
    if service_running; then
      echo "[noop] service $SVC already running." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" svc="$SVC" -- "service already running"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN start service -d $DB -s $SVC -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute to start service"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" start service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl start service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_running() { service_running; }
    postcheck "$SKILL" "$TASK" "$TIER" "service $SVC running" -- verify_running || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" -- "service started; undo via stop"
    exit "$EX_OK"
    ;;

  stop)
    TASK="svc-stop"
    print_banner "$TIER" "REVERSIBLE" "srvctl stop service ; --dry-run default, --execute to act (undo: start)"
    if ! service_exists || ! service_running; then
      echo "[noop] service $SVC not running (or not defined)." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" svc="$SVC" -- "service already stopped; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN stop service -d $DB -s $SVC -----" >&2
      echo "(reversible: restart with: $0 start -d $DB -s $SVC --execute)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute to stop service"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" stop service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl stop service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_stopped() { ! service_running; }
    postcheck "$SKILL" "$TASK" "$TIER" "service $SVC stopped" -- verify_stopped || exit "$EX_POSTCHECK"
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" -- "service stopped; undo via start"
    exit "$EX_OK"
    ;;

  modify)
    TASK="svc-modify"
    print_banner "$TIER" "REVERSIBLE" "srvctl modify service ; --dry-run default, --execute to act"
    service_exists || { echo "ERROR: service $SVC not defined; add it first." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "service not defined"; exit "$EX_PRECHECK"; }
    [ -z "$PREFERRED$AVAILABLE$CARDINALITY" ] && { echo "ERROR: modify needs at least one of --preferred/--available/--cardinality." >&2; exit "$EX_USAGE"; }
    [ -n "$PREFERRED" ] && ! valid_inst_list "$PREFERRED" && { echo "ERROR: --preferred list invalid." >&2; exit "$EX_USAGE"; }
    [ -n "$AVAILABLE" ] && ! valid_inst_list "$AVAILABLE" && { echo "ERROR: --available list invalid." >&2; exit "$EX_USAGE"; }
    FLAGS="$(build_add_modify_flags)"
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN modify service -d $DB -s $SVC$FLAGS -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute to modify service"
      exit "$EX_OK"
    fi
    set +e
    # shellcheck disable=SC2086
    "$ODB_SRVCTL_BIN" modify service -d "$DB" -s "$SVC" $FLAGS 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl modify service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" -- "service placement modified"
    exit "$EX_OK"
    ;;

  relocate)
    TASK="svc-relocate"
    print_banner "$TIER" "REVERSIBLE" "srvctl relocate service ; --dry-run default, --execute to act"
    service_exists || { echo "ERROR: service $SVC not defined." >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "service not defined"; exit "$EX_PRECHECK"; }
    { [ -z "$OLD_INST" ] || [ -z "$NEW_INST" ]; } && { echo "ERROR: relocate needs --old and --new instance names." >&2; exit "$EX_USAGE"; }
    { valid_ident "$OLD_INST" && valid_ident "$NEW_INST"; } || { echo "ERROR: --old/--new must be valid identifiers." >&2; exit "$EX_USAGE"; }
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN relocate service -d $DB -s $SVC -oldinst $OLD_INST -newinst $NEW_INST -----" >&2
      echo "(reversible: relocate back with --old $NEW_INST --new $OLD_INST)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute to relocate service"
      exit "$EX_OK"
    fi
    set +e
    "$ODB_SRVCTL_BIN" relocate service -d "$DB" -s "$SVC" -oldinst "$OLD_INST" -newinst "$NEW_INST" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl relocate service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" from="$OLD_INST" to="$NEW_INST" -- "service relocated; reversible by relocating back"
    exit "$EX_OK"
    ;;

  remove)
    TASK="svc-remove"
    print_banner "$TIER" "REVERSIBLE" "srvctl remove service ; --dry-run default, --execute + --confirm-remove to act"
    echo "********************************************************************************" >&2
    echo "WARNING: removing service $SVC. Clients connecting via this service WILL lose it" >&2
    echo "         until it is re-added. Reversible by re-adding with the same placement," >&2
    echo "         but in-flight sessions on it will be disconnected." >&2
    echo "********************************************************************************" >&2
    if ! service_exists; then
      echo "[noop] service $SVC not defined; nothing to remove." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop db="$DB" svc="$SVC" -- "service absent; nothing to do"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = true ]; then
      echo "----- [dry-run] would run: $ODB_SRVCTL_BIN stop service ... ; $ODB_SRVCTL_BIN remove service -d $DB -s $SVC -----" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop db="$DB" svc="$SVC" -- "dry-run preview; --execute (and --confirm-remove) to remove service"
      exit "$EX_OK"
    fi
    if [ "$CONFIRM_REMOVE" != "yes" ]; then
      echo "ERROR: removing a service requires --confirm-remove in addition to --execute." >&2
      log_event "$SKILL" "$TASK" "$TIER" false blocked code="$EX_USAGE" db="$DB" svc="$SVC" -- "remove blocked: --confirm-remove missing"
      exit "$EX_USAGE"
    fi
    # Stop first (idempotent), then remove. srvctl remove refuses a running service.
    # Capture the stop rc EXPLICITLY (PIPESTATUS only reflects the last pipeline, so a
    # failed stop would otherwise be masked) and fail clearly if the stop did not succeed.
    set +e
    if service_running; then
      "$ODB_SRVCTL_BIN" stop service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
      stop_rc=${PIPESTATUS[0]}
      if [ "$stop_rc" -ne 0 ]; then
        set -e
        log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl stop service (pre-remove) failed (rc=$stop_rc)"
        exit "$EX_GENERAL"
      fi
    fi
    "$ODB_SRVCTL_BIN" remove service -d "$DB" -s "$SVC" 2>&1 | _odb_redact
    rc=${PIPESTATUS[0]}
    set -e
    [ "$rc" -ne 0 ] && { log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db="$DB" svc="$SVC" -- "srvctl remove service failed (rc=$rc)"; exit "$EX_GENERAL"; }
    verify_removed() { ! service_exists; }
    postcheck "$SKILL" "$TASK" "$TIER" "service $SVC removed" -- verify_removed || exit "$EX_POSTCHECK"
    emit_metric "$SKILL" "$TASK" "$TIER" false service_removed 1
    log_event "$SKILL" "$TASK" "$TIER" false ok db="$DB" svc="$SVC" -- "service removed; re-add to restore"
    exit "$EX_OK"
    ;;
esac
