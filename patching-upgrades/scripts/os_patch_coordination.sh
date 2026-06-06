#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# os_patch_coordination.sh - Coordinate the Oracle stack AROUND an OS patching /
# reboot window. This is the reversible orchestration the DBA owns; it does NOT patch
# the OS and does NOT reboot the host (that is the sysadmin's action, gated as TIER 3
# in references/runbooks.md#os-patch). What it DOES, idempotently and reversibly:
#   quiesce  -> capture a guaranteed restore point (backout anchor), then gracefully
#               stop the database + listener (srvctl if Grid-managed, else sqlplus/lsnrctl)
#               so the OS team can patch/reboot cleanly.
#   resume   -> start listener + database back up after the OS work, then run the
#               in-DB readiness report to confirm health.
#   status   -> (T1) read-only: show DB/listener/Grid state + readiness (no change).
#
# Mechanism: script (OS/host: srvctl/lsnrctl/sqlplus startup-shutdown cannot go through
# SQLcl MCP). The read-only in-DB readiness check goes through SQLcl MCP (dba_ai_conn).
# This host orchestration will later front the guarded "oracle-dba-ops" MCP.
#
# Why TIER 2 (reversible): a graceful stop/start is fully reversible (resume restores
# service) and we anchor it with a guaranteed restore point. The OS patch + reboot
# itself is NOT performed here.
#
#   --dry-run (DEFAULT) print the exact stop/start plan; change nothing.
#   --execute           perform the quiesce/resume.
#
# Idempotent:
#   quiesce on an already-stopped DB -> no-op (logs noop). Restore point that already
#           exists -> reused (no-op). resume on an already-open DB -> no-op.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_DB_UNIQUE_NAME  Grid/srvctl database name (enables srvctl path)  (optional)
#   ODB_ORACLE_SID      SID for the sqlplus fallback path                (default $ORACLE_SID)
#   ODB_LISTENER        listener name for srvctl/lsnrctl                 (default LISTENER)
#   ODB_GRP_NAME        guaranteed restore point name to create/reuse
#                       (default OS_PATCH_<UTCdate>)
#   ODB_SRVCTL_BIN      path to srvctl (default $ORACLE_HOME/bin/srvctl; optional)
#
# Topology: single_instance (sqlplus/lsnrctl) AND data_guard (stop the standby-apply
# coordination is noted in the runbook). RAC uses srvctl when ODB_DB_UNIQUE_NAME set.
# 19c & 23ai: srvctl/sqlplus/lsnrctl identical. See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="patching"
TIER="T2"
RUNBOOK_OS=".claude/skills/oracle-dba/patching-upgrades/references/runbooks.md#os-patch"

DB_UNIQUE_NAME="${ODB_DB_UNIQUE_NAME:-}"
ORACLE_SID_T="${ODB_ORACLE_SID:-${ORACLE_SID:-}}"
LISTENER="${ODB_LISTENER:-LISTENER}"
GRP_NAME="${ODB_GRP_NAME:-OS_PATCH_$(date -u +%Y%m%d)}"
SRVCTL_BIN="${ODB_SRVCTL_BIN:-${ORACLE_HOME:+$ORACLE_HOME/bin/srvctl}}"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  quiesce|resume|status) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected quiesce|resume|status)." >&2; usage; exit "$EX_USAGE" ;;
esac
ORIG_ARGS=("$@")

# Validate restore point name (Oracle identifier; no injection).
if ! printf '%s' "$GRP_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: ODB_GRP_NAME '$GRP_NAME' is not a valid restore point identifier." >&2
  log_event "$SKILL" "os-patch-$SUBCMD" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid GRP name"
  exit "$EX_USAGE"
fi

use_srvctl() { [ -n "$DB_UNIQUE_NAME" ] && [ -n "$SRVCTL_BIN" ] && [ -x "$SRVCTL_BIN" ]; }

# ============================ STATUS (T1) ===================================
if [ "$SUBCMD" = "status" ]; then
  print_banner "T1" "OBSERVE" "show DB/listener/Grid state + readiness (read-only)"
  if use_srvctl; then
    echo "----- srvctl status database -d $DB_UNIQUE_NAME -----" >&2
    "$SRVCTL_BIN" status database -d "$DB_UNIQUE_NAME" 2>&1 | _odb_redact || true
    "$SRVCTL_BIN" status listener -l "$LISTENER" 2>&1 | _odb_redact || true
  else
    echo "----- lsnrctl status $LISTENER -----" >&2
    command -v lsnrctl >/dev/null 2>&1 && lsnrctl status "$LISTENER" 2>&1 | _odb_redact || echo "(lsnrctl not on PATH)" >&2
  fi
  echo "----- in-DB readiness (SQLcl dba_ai_conn, read-only) -----" >&2
  connect_db "$SKILL" "os-patch-status" "@$SQL_DIR/patch_readiness.sql" || true
  log_event "$SKILL" "os-patch-status" "T1" false ok -- "OS-patch coordination status reported"
  exit "$EX_OK"
fi

# ============================ QUIESCE / RESUME (T2) =========================
require_dry_run "${ORIG_ARGS[@]}"

# ---- QUIESCE ----
if [ "$SUBCMD" = "quiesce" ]; then
  TASK="os-patch-quiesce"
  print_banner "$TIER" "REVERSIBLE" "anchor restore point + graceful stop DB/listener ; --dry-run default, --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] WOULD, in order:" >&2
    echo "    1) create guaranteed restore point '$GRP_NAME' (backout anchor; reused if present)" >&2
    if use_srvctl; then
      echo "    2) $SRVCTL_BIN stop database -d $DB_UNIQUE_NAME -o immediate" >&2
      echo "    3) $SRVCTL_BIN stop listener -l $LISTENER" >&2
    else
      echo "    2) sqlplus / AS SYSDBA: SHUTDOWN IMMEDIATE  (SID=${ORACLE_SID_T:-<inherited>})" >&2
      echo "       NOTE: this SYSDBA stop is NOT auto-executed — it requires an approval" >&2
      echo "             token (--token / ODB_APPROVAL_TOKEN) or the operator running it" >&2
      echo "             interactively per references/runbooks.md#os-patch." >&2
      echo "    3) lsnrctl stop $LISTENER" >&2
    fi
    echo "[dry-run] (OS patch + reboot are NOT performed here: references/runbooks.md#os-patch)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop grp="$GRP_NAME" -- "dry-run: printed quiesce plan; changed nothing"
    exit "$EX_OK"
  fi

  # 1) Backout anchor: guaranteed restore point (idempotent — reuse if exists).
  #    Requires ARCHIVELOG + FRA; the SQL no-ops if the name already exists.
  rp_create() {
    connect_db "$SKILL" "$TASK" \
"DECLARE n NUMBER; BEGIN
   SELECT COUNT(*) INTO n FROM v\$restore_point WHERE UPPER(name)=UPPER('$GRP_NAME');
   IF n=0 THEN EXECUTE IMMEDIATE 'CREATE RESTORE POINT \"$GRP_NAME\" GUARANTEE FLASHBACK DATABASE'; END IF;
 END;
/
SELECT name FROM v\$restore_point WHERE UPPER(name)=UPPER('$GRP_NAME');" \
      | grep -qi "$GRP_NAME"
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "ARCHIVELOG mode (for guaranteed restore point)" -- \
        bash -c "set -e; . '$SCRIPT_DIR/../../_common/scripts/lib.sh'; connect_db '$SKILL' '$TASK' 'SELECT log_mode FROM v\$database;' | grep -qi ARCHIVELOG"; then
    echo "ERROR: database not in ARCHIVELOG mode; cannot create a guaranteed restore point anchor." >&2
    exit "$EX_PRECHECK"
  fi
  if ! rp_create; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" grp="$GRP_NAME" -- "failed to ensure restore point anchor"
    exit "$EX_GENERAL"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false restore_point_anchored 1

  # 2) Graceful stop. Idempotent: stopping an already-down DB is a no-op.
  #    Grid-managed (srvctl) stop is a reversible T2 service stop and self-executes.
  #    The sqlplus "/ AS SYSDBA" fallback is a SYSDBA full-instance SHUTDOWN: per the
  #    foundation (SYSDBA is a T3 exception, never auto-executed) it does NOT self-run
  #    here. It is gated by require_approval_token and routed to references/runbooks.md#os-patch
  #    so the operator supplies the SYSDBA action interactively.
  if use_srvctl; then
    echo "----- srvctl stop database/listener -----" >&2
    set +e
    "$SRVCTL_BIN" stop database -d "$DB_UNIQUE_NAME" -o immediate 2>&1 | _odb_redact
    stop_db_rc=${PIPESTATUS[0]}
    "$SRVCTL_BIN" stop listener -l "$LISTENER" 2>&1 | _odb_redact
    stop_lsnr_rc=${PIPESTATUS[0]}
    set -e
    if [ "$stop_db_rc" -ne 0 ] || [ "$stop_lsnr_rc" -ne 0 ]; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db_rc="$stop_db_rc" lsnr_rc="$stop_lsnr_rc" -- "srvctl stop database/listener reported a non-zero exit; stack NOT confirmed down"
      echo "ERROR: srvctl stop returned non-zero (db=$stop_db_rc listener=$stop_lsnr_rc). Investigate before handing the host to the OS team." >&2
      exit "$EX_GENERAL"
    fi
  else
    # SYSDBA SHUTDOWN is a T3 exception: never auto-execute a full-instance stop as SYSDBA.
    echo "----- SYSDBA stop requested (no Grid/srvctl path available) -----" >&2
    if ! command -v sqlplus >/dev/null 2>&1; then
      echo "ERROR: neither srvctl (ODB_DB_UNIQUE_NAME) nor sqlplus available to stop the DB." >&2
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "no stop mechanism available"
      exit "$EX_GENERAL"
    fi
    echo "The only available stop mechanism is 'sqlplus / AS SYSDBA: SHUTDOWN IMMEDIATE'." >&2
    echo "A full-instance SHUTDOWN as SYSDBA is a service-outage operation and is NOT" >&2
    echo "auto-executed. The restore point anchor '$GRP_NAME' has been created." >&2
    if ! require_approval_token "$SKILL" "$TASK" "$RUNBOOK_OS" "${ODB_APPROVAL_TOKEN:-}"; then
      echo "Supply the SYSDBA SHUTDOWN/STARTUP interactively per the runbook: $RUNBOOK_OS" >&2
      exit "$EX_APPROVAL"
    fi
    # Token accepted -> the operator authorises the SYSDBA stop under their authority.
    set +e
    printf 'SHUTDOWN IMMEDIATE\nEXIT\n' | sqlplus -S -L / as sysdba 2>&1 | _odb_redact
    stop_db_rc=${PIPESTATUS[0]}
    command -v lsnrctl >/dev/null 2>&1 && { lsnrctl stop "$LISTENER" 2>&1 | _odb_redact; }
    set -e
    if [ "$stop_db_rc" -ne 0 ]; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db_rc="$stop_db_rc" -- "sqlplus SHUTDOWN IMMEDIATE reported a non-zero exit; stack NOT confirmed down"
      echo "ERROR: SHUTDOWN IMMEDIATE returned non-zero ($stop_db_rc) — active sessions may be blocking. DB NOT confirmed down." >&2
      exit "$EX_GENERAL"
    fi
  fi

  # Postcheck: confirm the instance is actually DOWN before handing the host to the OS
  # team. If dba_ai_conn STILL connects and the DB is OPEN, the quiesce failed silently
  # (e.g. SHUTDOWN blocked by active sessions). A failed connect / non-OPEN state is the
  # success signal here, so we assert the DB is NOT reachable as OPEN.
  quiesce_postcheck() {
    local out
    out="$(connect_db "$SKILL" "$TASK" "SELECT open_mode FROM v\$database;" 2>&1)" || return 0
    # connect_db succeeded; only a still-OPEN database is a failure.
    if printf '%s' "$out" | grep -qi 'READ WRITE\|READ ONLY'; then
      return 1
    fi
    return 0
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "instance DOWN (not reachable as OPEN) after quiesce" -- quiesce_postcheck; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" grp="$GRP_NAME" -- "quiesce postcheck failed: database still OPEN/reachable; do NOT hand the host to the OS team"
    echo "ERROR: database still appears OPEN after the stop step. Do NOT reboot the host. Investigate." >&2
    exit "$EX_POSTCHECK"
  fi

  log_event "$SKILL" "$TASK" "$TIER" false ok grp="$GRP_NAME" -- "stack quiesced for OS patch window (restore point anchored; DB+listener stopped and verified DOWN)"
  echo "================================================================" >&2
  echo " QUIESCE complete. Hand off to the OS team for patch + reboot." >&2
  echo " Backout anchor: guaranteed restore point '$GRP_NAME'." >&2
  echo " After OS work, run:  os_patch_coordination.sh resume --execute" >&2
  echo "================================================================" >&2
  exit "$EX_OK"
fi

# ---- RESUME ----
if [ "$SUBCMD" = "resume" ]; then
  TASK="os-patch-resume"
  print_banner "$TIER" "REVERSIBLE" "start listener + database, verify health ; --dry-run default, --execute to act"

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] WOULD, in order:" >&2
    if use_srvctl; then
      echo "    1) $SRVCTL_BIN start listener -l $LISTENER" >&2
      echo "    2) $SRVCTL_BIN start database -d $DB_UNIQUE_NAME" >&2
    else
      echo "    1) lsnrctl start $LISTENER" >&2
      echo "    2) sqlplus / AS SYSDBA: STARTUP  (SID=${ORACLE_SID_T:-<inherited>})" >&2
      echo "       NOTE: this SYSDBA startup is NOT auto-executed — it requires an approval" >&2
      echo "             token (--token / ODB_APPROVAL_TOKEN) or the operator running it" >&2
      echo "             interactively per references/runbooks.md#os-patch." >&2
    fi
    echo "    3) run in-DB readiness report (sql/patch_readiness.sql) to confirm health" >&2
    echo "[dry-run] NOTE: the guaranteed restore point '$GRP_NAME' is NOT dropped here" >&2
    echo "          (dropping it is a separate, deliberate step once the patch is signed off)." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop grp="$GRP_NAME" -- "dry-run: printed resume plan; changed nothing"
    exit "$EX_OK"
  fi

  # Grid-managed (srvctl) start self-executes (reversible T2). The sqlplus "/ AS SYSDBA"
  # STARTUP fallback is a SYSDBA operation and does NOT auto-execute; it is gated by
  # require_approval_token and routed to references/runbooks.md#os-patch.
  if use_srvctl; then
    echo "----- srvctl start listener/database -----" >&2
    set +e
    "$SRVCTL_BIN" start listener -l "$LISTENER" 2>&1 | _odb_redact
    start_lsnr_rc=${PIPESTATUS[0]}
    "$SRVCTL_BIN" start database -d "$DB_UNIQUE_NAME" 2>&1 | _odb_redact
    start_db_rc=${PIPESTATUS[0]}
    set -e
    if [ "$start_db_rc" -ne 0 ]; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db_rc="$start_db_rc" lsnr_rc="$start_lsnr_rc" -- "srvctl start database reported a non-zero exit"
      echo "ERROR: srvctl start database returned non-zero ($start_db_rc)." >&2
      exit "$EX_GENERAL"
    fi
  else
    echo "----- SYSDBA STARTUP requested (no Grid/srvctl path available) -----" >&2
    if ! command -v sqlplus >/dev/null 2>&1; then
      echo "ERROR: neither srvctl nor sqlplus available to start the DB." >&2
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "no start mechanism available"
      exit "$EX_GENERAL"
    fi
    echo "The only available start mechanism is 'sqlplus / AS SYSDBA: STARTUP'." >&2
    echo "A SYSDBA STARTUP is not auto-executed; it requires an approval token or the" >&2
    echo "operator supplying it interactively per the runbook." >&2
    if ! require_approval_token "$SKILL" "$TASK" "$RUNBOOK_OS" "${ODB_APPROVAL_TOKEN:-}"; then
      echo "Supply the SYSDBA STARTUP interactively per the runbook: $RUNBOOK_OS" >&2
      exit "$EX_APPROVAL"
    fi
    set +e
    command -v lsnrctl >/dev/null 2>&1 && { lsnrctl start "$LISTENER" 2>&1 | _odb_redact; }
    printf 'STARTUP\nALTER PLUGGABLE DATABASE ALL OPEN;\nEXIT\n' | sqlplus -S -L / as sysdba 2>&1 | _odb_redact
    start_db_rc=${PIPESTATUS[0]}
    set -e
    if [ "$start_db_rc" -ne 0 ]; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" db_rc="$start_db_rc" -- "sqlplus STARTUP reported a non-zero exit"
      echo "ERROR: STARTUP returned non-zero ($start_db_rc)." >&2
      exit "$EX_GENERAL"
    fi
  fi

  # Postcheck: DB open + readiness report runs clean (via SQLcl dba_ai_conn).
  resume_postcheck() {
    connect_db "$SKILL" "$TASK" "SELECT open_mode FROM v\$database;" | grep -qi 'READ WRITE'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "database OPEN READ WRITE after resume" -- resume_postcheck; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "database did not reopen READ WRITE after resume"
    exit "$EX_POSTCHECK"
  fi
  echo "----- post-resume readiness report -----" >&2
  connect_db "$SKILL" "$TASK" "@$SQL_DIR/patch_readiness.sql" || true

  log_event "$SKILL" "$TASK" "$TIER" false ok grp="$GRP_NAME" -- "stack resumed after OS patch window; DB OPEN and verified"
  echo "RESUME complete. Once the patch is signed off, drop the restore point '$GRP_NAME'" >&2
  echo "via backup-and-recovery/scripts/restore_point.sh drop --name $GRP_NAME --confirm-drop --execute" >&2
  exit "$EX_OK"
fi
