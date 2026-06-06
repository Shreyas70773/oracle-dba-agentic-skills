#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Database shutdown / decommission - orderly PARK (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does (REVERSIBLE "park", NOT a drop):
#   * Cleanly stops the instance with SHUTDOWN IMMEDIATE (single_instance) or
#     `srvctl stop database -o immediate` (when --use-srvctl). The DB is left
#     intact on disk and can be restarted with STARTUP / `srvctl start database`.
#   * Optionally disables auto-restart (--disable-autostart) so the parked DB does
#     not come back on host reboot: `srvctl disable database` (Grid) - documented
#     for OS-service/oratab cases in references/runbooks.md#park.
#   * Precheck via dba_ai_conn runs sql/shutdown_readiness.sql, which fails CLOSED
#     when this is a PRIMARY with valid standbys AND many active sessions (forces
#     Data Guard coordination first). Light guard otherwise.
#   * Idempotency: if the instance is already DOWN -> noop (exit 0).
#   * Dry-run is DEFAULT: prints the exact shutdown command, changes nothing.
#
# WHY T2 (not T3): a clean SHUTDOWN IMMEDIATE is reversible (STARTUP brings it back;
#   no data is removed). The IRREVERSIBLE end-states - DROP DATABASE, deleting
#   datafiles, removing the instance/oratab/Grid resource - are T3 runbook actions
#   -> references/runbooks.md#decommission and #secure-destruction.
#
# Auth: the SHUTDOWN needs SYSDBA. This script uses LOCAL OS authentication only
#   (`sqlplus / as sysdba` or `srvctl`), never a password on argv. The read-only
#   precheck uses the wallet-backed dba_ai_conn (never SYS/SYSTEM).
#
# Usage:
#   park_database.sh [--db-unique-name NAME] [--use-srvctl] [--disable-autostart] [--execute]
#
# Options:
#   --db-unique-name N   DB unique name for srvctl (required with --use-srvctl)
#   --use-srvctl         stop via Grid Infrastructure srvctl instead of sqlplus
#   --disable-autostart  also `srvctl disable database` so it stays down on reboot
#   --execute            actually shut down (otherwise dry-run preview only)
#   --dry-run            force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

set -euo pipefail

SKILL="decommission"
TASK="park-database"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "orderly shutdown/park (reversible) ; --dry-run default ; --execute to act"

usage() { sed -n '2,43p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
DB_UNIQUE_NAME=""
USE_SRVCTL="no"
DISABLE_AUTOSTART="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --db-unique-name)    DB_UNIQUE_NAME="${2:?}"; shift 2 ;;
    --use-srvctl)        USE_SRVCTL="yes"; shift ;;
    --disable-autostart) DISABLE_AUTOSTART="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ "$USE_SRVCTL" = "yes" ] && [ -z "$DB_UNIQUE_NAME" ]; then
  echo "ERROR: --use-srvctl requires --db-unique-name NAME." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "srvctl without db-unique-name"
  exit "$EX_USAGE"
fi

# Build the exact stop command(s) we will run / preview.
if [ "$USE_SRVCTL" = "yes" ]; then
  STOP_CMD="srvctl stop database -db $DB_UNIQUE_NAME -o immediate"
  [ "$DISABLE_AUTOSTART" = "yes" ] && STOP_CMD="$STOP_CMD ; srvctl disable database -db $DB_UNIQUE_NAME"
else
  STOP_CMD="sqlplus -s / as sysdba <<'EOF' ... SHUTDOWN IMMEDIATE; ... EOF"
fi

# ---- idempotency: is the instance already down? (probe via dba_ai_conn) ----
set +e
PROBE="$(connect_db "$SKILL" "$TASK" "SELECT status FROM v\$instance;" 2>/dev/null)"
PROBE_RC=$?
set -e
if [ "$PROBE_RC" -ne 0 ]; then
  # Cannot connect: most likely already down. Treat as idempotent no-op.
  echo "[noop] instance not reachable via dba_ai_conn (already parked/down)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "instance already down; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN path ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] readiness precheck (read-only) -----" >&2
  set +e
  connect_db "$SKILL" "$TASK" "@$SQL_DIR/shutdown_readiness.sql" >&2
  set -e
  echo "----- [dry-run] stop command that WOULD run -----" >&2
  echo "$STOP_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop use_srvctl="$USE_SRVCTL" -- "dry-run preview; --execute to shut down"
  exit "$EX_OK"
fi

# ---- EXECUTE path ----
# Precheck (fails closed for an uncoordinated PRIMARY-with-standbys + busy DB).
pk() { connect_db "$SKILL" "$TASK" "@$SQL_DIR/shutdown_readiness.sql"; }
if ! precheck "$SKILL" "$TASK" "$TIER" "shutdown readiness (DG-aware)" -- pk; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok use_srvctl="$USE_SRVCTL" -- "starting orderly shutdown/park"

if [ "$USE_SRVCTL" = "yes" ]; then
  if ! command -v srvctl >/dev/null 2>&1; then
    echo "ERROR: srvctl not found on PATH." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "srvctl missing"
    exit "$EX_GENERAL"
  fi
  set +e
  srvctl stop database -db "$DB_UNIQUE_NAME" -o immediate
  STOP_RC=$?
  if [ "$STOP_RC" -eq 0 ] && [ "$DISABLE_AUTOSTART" = "yes" ]; then
    srvctl disable database -db "$DB_UNIQUE_NAME"; STOP_RC=$?
  fi
  set -e
else
  if ! command -v sqlplus >/dev/null 2>&1; then
    echo "ERROR: sqlplus not found on PATH." >&2
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "sqlplus missing"
    exit "$EX_GENERAL"
  fi
  # Local OS-auth SYSDBA only; no password anywhere.
  set +e
  SP_OUT="$(sqlplus -s / as sysdba <<'EOF' 2>&1
WHENEVER SQLERROR EXIT FAILURE
SET HEADING OFF FEEDBACK OFF
SHUTDOWN IMMEDIATE;
EXIT;
EOF
)"
  STOP_RC=$?
  set -e
  printf '%s\n' "$SP_OUT" | _odb_redact >&2
fi

if [ "$STOP_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" rc="$STOP_RC" -- "shutdown/park failed"
  exit "$EX_GENERAL"
fi

# ---- Postcheck: instance must now be UNREACHABLE (down). ----
set +e
connect_db "$SKILL" "$TASK" "SELECT status FROM v\$instance;" >/dev/null 2>&1
POST_RC=$?
set -e
if [ "$POST_RC" -eq 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "instance still reachable after shutdown"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false park_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok disabled_autostart="$DISABLE_AUTOSTART" -- "database parked (cleanly shut down); reversible via STARTUP/srvctl start"
exit "$EX_OK"
