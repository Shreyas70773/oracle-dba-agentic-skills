#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Service restart per runbook (L1). Restarts a RESTARTABLE Oracle service component
# whose restart is reversible and low blast radius:
#   listener     - the local TNS listener (lsnrctl / srvctl)         [T2, reversible]
#   ofs|dbfs     - (not implemented; route to ops) -> refused
#
# Restarting the DATABASE INSTANCE (shutdown/startup) is NOT done here: it is an
# outage-causing, not-trivially-reversible action and is TIER 3 -> see
# references/runbooks.md#service-restart (db-instance and clusterware sections).
# This script will REFUSE --target instance|database and print the runbook pointer.
#
# Idempotent: if the chosen service is already healthy AND --only-if-down is set,
# it no-ops. Otherwise a restart is a clean stop+start that returns to the same
# running state (reversible by re-running). Runs on Oracle 19c and 23ai, EE,
# single_instance + Data Guard. On Data Guard / RAC use srvctl (auto-detected).
#
# Host action: this is an OS/host operation (lsnrctl/srvctl) and CANNOT go through
# SQLcl MCP (restrict level 4 = no host commands). It is intended to later front a
# guarded "oracle-dba-ops" MCP tool. Secrets are never used here (OS/wallet auth).
#
# Usage:
#   service_restart.sh --target listener [--name LISTENER] [--only-if-down] [--execute]
#   service_restart.sh --target listener                     # dry-run preview (default)
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="incident"
TASK="service-restart"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

RUNBOOK_REL=".claude/skills/oracle-dba/incident-problem-management/references/runbooks.md#service-restart"

TARGET=""
NAME="LISTENER"
ONLY_IF_DOWN="no"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --target listener [--name LISTENER] [--only-if-down] [--execute]
  --target listener   Component to restart. Only 'listener' is T2-safe here.
                      'instance'/'database'/'clusterware' are T3 -> runbook (refused).
  --name <NAME>       Listener name (default LISTENER). Used for lsnrctl / srvctl.
  --only-if-down      No-op if the service is already up (idempotent guard).
  --execute           Perform the restart. Without it: dry-run preview only (DEFAULT).
  --dry-run           Force preview (default).
  --help              Show this help.
Host operation (lsnrctl/srvctl); OS/wallet auth only; no credentials on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target)       TARGET="${2:?value required}"; shift 2 ;;
    --name)         NAME="${2:?value required}"; shift 2 ;;
    --only-if-down) ONLY_IF_DOWN="yes"; shift ;;
    --execute|--dry-run) shift ;;
    --help|-h)      usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$TARGET" ]; then
  echo "ERROR: --target is required (listener)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --target"
  exit "$EX_USAGE"
fi
# Listener name must be a plain identifier (blocks command injection into lsnrctl).
if ! printf '%s' "$NAME" | grep -Eq '^[A-Za-z0-9_]{1,30}$'; then
  echo "ERROR: --name '$NAME' is not a valid listener name." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid listener name"
  exit "$EX_USAGE"
fi

# T3 guard: instance/database/clusterware restarts NEVER self-execute.
case "$TARGET" in
  instance|database|db|clusterware|crs|asm)
    echo "REFUSED: restarting '$TARGET' is a TIER-3 outage action and is NOT self-executed." >&2
    echo "         Follow the runbook: $RUNBOOK_REL" >&2
    log_event "$SKILL" "$TASK" T3 "${ODB_DRY_RUN:-true}" blocked code="$EX_APPROVAL" target="$TARGET" -- "T3 restart refused; see runbook $RUNBOOK_REL"
    exit "$EX_APPROVAL"
    ;;
  listener) : ;;
  *)
    echo "ERROR: unsupported --target '$TARGET'." >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" target="$TARGET" -- "unsupported target"
    exit "$EX_USAGE" ;;
esac

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "restart listener $NAME ; --dry-run default ; --execute to act"

# Pick the management tool: prefer srvctl when present (Grid Infra / RAC / restart);
# else fall back to lsnrctl. Neither accepts credentials.
have() { command -v "$1" >/dev/null 2>&1; }
USE_SRVCTL="no"
if have srvctl; then USE_SRVCTL="yes"; fi

listener_status() {
  if [ "$USE_SRVCTL" = yes ]; then srvctl status listener -l "$NAME" 2>/dev/null
  else lsnrctl status "$NAME" 2>/dev/null; fi
}
listener_up() { listener_status | grep -Eqi 'is running|The command completed successfully'; }

# Idempotency / only-if-down guard.
if [ "$ONLY_IF_DOWN" = yes ] && listener_up; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target=listener name="$NAME" -- "listener already up and --only-if-down set; no-op"
  exit "$EX_OK"
fi

if [ "$USE_SRVCTL" = yes ]; then
  STOP_CMD="srvctl stop listener -l $NAME"
  START_CMD="srvctl start listener -l $NAME"
else
  STOP_CMD="lsnrctl stop $NAME"
  START_CMD="lsnrctl start $NAME"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would restart listener '$NAME' via $( [ "$USE_SRVCTL" = yes ] && echo srvctl || echo lsnrctl ):" >&2
  echo "    $STOP_CMD" >&2
  echo "    $START_CMD" >&2
  echo "(reversible: a restart returns the listener to the running state; re-run to repeat)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop target=listener name="$NAME" -- "dry-run preview; --execute to restart"
  exit "$EX_OK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok target=listener name="$NAME" -- "restarting listener (stop+start)"
set +e
# shellcheck disable=SC2086
$STOP_CMD  >/dev/null 2>&1
# shellcheck disable=SC2086
$START_CMD >/dev/null 2>&1
set -e

# Postcheck: listener is up again.
if ! postcheck "$SKILL" "$TASK" "$TIER" "listener $NAME running after restart" -- listener_up; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" name="$NAME" -- "listener not running after restart"
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok target=listener name="$NAME" -- "listener restarted and confirmed running"
exit "$EX_OK"
