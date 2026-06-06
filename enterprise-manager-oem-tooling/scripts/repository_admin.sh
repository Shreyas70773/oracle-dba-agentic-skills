#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# repository_admin.sh - OEM (Cloud Control) Management Repository administration.
# The repository is an ordinary Oracle DB hosting the SYSMAN schema; the OMS is the
# middle tier. This wrapper covers the REVERSIBLE / read-heavy admin operations.
# Actions:
#   - status        : (read-only; behaves T1) OMS + repository status via emctl + a
#                     read-only repository-health probe through dba_ai_conn. Safe.
#   - gather-stats  : gather optimizer stats for the SYSMAN repository schema using
#                     the supported SYSMAN.gather_stats / DBMS_STATS path. Reversible
#                     (stats are restorable from history; re-runnable). T2.
#   - resume        : RESUME repository DBMS_SCHEDULER collection jobs (re-enable the
#                     SYSMAN DBMS jobs). Idempotent: noop if already running. T2.
#   - pause         : PAUSE/disable the SYSMAN repository DBMS_SCHEDULER collection
#                     jobs for maintenance (REVERSIBLE: 'resume' re-enables). T2.
#
# Routing: emctl (OMS control) and emcli are HOST-boundary tools (no SQLcl MCP path).
# In-DB repository probes/maintenance go through dba_ai_conn (sql/*.sql + supported
# SYSMAN package calls). emctl status is read-only here. DESTRUCTIVE repository work
# (full repository re-create, AQ/loader reset, purge-policy redesign, DROP SYSMAN,
# repository move) is TIER-3 and lives in references/runbooks.md, NOT here.
#
# Secrets: emcli/emctl authenticate via a pre-established session / wallet. SQLcl uses
# the dba_ai_conn saved connection (wallet). NEVER a password on argv/env; plaintext
# patterns are refused. SYSMAN-owned maintenance is run via dba_ai_conn's authorised
# grants, never by hardcoding the SYSMAN password.
#
# Usage:
#   repository_admin.sh status                       (read-only; safe)
#   repository_admin.sh gather-stats --execute
#   repository_admin.sh resume       --execute
#   repository_admin.sh pause        --execute
#
# 19c & 23ai: emctl verbs and the SYSMAN stats path are EM-version-driven; the
# repository runs on either release. See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="oem"
TIER="T2"
ODB_EMCTL_BIN="${ODB_EMCTL_BIN:-emctl}"     # $OMS_HOME/bin/emctl on the OMS host
SQL_DIR="$SCRIPT_DIR/../sql"
# Destructive repository ops (DROP SYSMAN, AQ/loader reset, purge redesign, repo
# move) are refused by this T2 wrapper and routed to this T3 runbook anchor.
RUNBOOK=".claude/skills/oracle-dba/enterprise-manager-oem-tooling/references/runbooks.md#repo-destructive"

ACTION="${1:-}"; [ "$#" -gt 0 ] && shift || true

usage() {
  cat >&2 <<EOF
Usage:
  $(basename "$0") status                  (read-only OMS + repository health; safe)
  $(basename "$0") gather-stats --execute   (gather SYSMAN schema optimizer stats)
  $(basename "$0") resume       --execute   (resume SYSMAN repository collection jobs)
  $(basename "$0") pause        --execute   (pause SYSMAN repository collection jobs)
T2: --dry-run is the DEFAULT (prints the plan, changes nothing). --execute to act.
emctl/emcli must already be logged in out-of-band (wallet). SQLcl uses dba_ai_conn.
DESTRUCTIVE repository work (re-create, AQ reset, purge redesign, OMS/repo upgrade)
is TIER-3: see references/runbooks.md (require_approval_token), never run here.
EOF
}

case "$ACTION" in
  status|gather-stats|resume|pause) : ;;
  -h|--help|"") usage; [ -z "$ACTION" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  drop|recreate|create|aq-reset|purge|move|relocate)
    echo "ERROR: '$ACTION' is a DESTRUCTIVE/structural repository operation — refused by this T2 wrapper." >&2
    echo "       It is TIER-3 and human-driven only. See: $RUNBOOK" >&2
    usage; exit "$EX_USAGE" ;;
  *) echo "ERROR: unknown action '$ACTION'" >&2; usage; exit "$EX_USAGE" ;;
esac

# Drop the dry-run flags out of the remaining args before scanning for unknowns.
for a in "$@"; do
  case "$a" in
    --dry-run|--execute|-h|--help) : ;;
    *) echo "ERROR: unknown argument '$a'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "OEM repository administration ; --dry-run default, --execute to act"
require_dry_run "$@"

TASK="repo-$ACTION"

emctl_present() { command -v "$ODB_EMCTL_BIN" >/dev/null 2>&1; }

# ---- status (read-only; behaves T1 even though wrapper tier is T2) ------------
do_status() {
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "OMS + repository status (read-only)"
  if emctl_present; then
    echo "=== emctl status oms -details (OMS middle tier) ===" >&2
    set +e; "$ODB_EMCTL_BIN" status oms -details 2>&1 | _odb_redact; set -e
  else
    echo "NOTE: emctl '$ODB_EMCTL_BIN' not on PATH (run on the OMS host for OMS status)." >&2
  fi
  echo "=== repository_health.sql (via dba_ai_conn, read-only) ===" >&2
  # Read-only repository health through the SQLcl MCP saved connection.
  connect_db "$SKILL" "$TASK" "@$SQL_DIR/repository_health.sql" || \
    log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "repository_health.sql via dba_ai_conn failed (non-fatal for status)"
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "repository status complete"
  exit "$EX_OK"
}

# ---- gather-stats: SYSMAN schema optimizer stats (supported repo path) --------
do_gather_stats() {
  # Precheck: SYSMAN must be visible from dba_ai_conn.
  sysman_visible() {
    connect_db "$SKILL" "$TASK" "SELECT COUNT(*) FROM all_users WHERE username='SYSMAN';" 2>/dev/null | grep -Eq '[1-9]'
  }
  if ! precheck "$SKILL" "$TASK" "$TIER" "SYSMAN repository schema visible" -- sysman_visible; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "SYSMAN not visible via dba_ai_conn; run on the repository DB with repo-admin grants"
    exit "$EX_PRECHECK"
  fi
  # Supported repo stats path: SYSMAN.gather_stats job (preferred); fall back to a
  # DBMS_STATS.gather_schema_stats('SYSMAN') if the package proc is unavailable. Both
  # are reversible (stats restorable from DBA_OPTSTAT history) and re-runnable.
  local stats_sql="BEGIN
  BEGIN
    SYSMAN.gather_stats;
  EXCEPTION WHEN OTHERS THEN
    DBMS_STATS.GATHER_SCHEMA_STATS(ownname=>'SYSMAN', options=>'GATHER AUTO', cascade=>TRUE, no_invalidate=>FALSE);
  END;
END;
/"
  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] would run (via dba_ai_conn) the supported SYSMAN repository stats gather:" >&2
    echo "          SYSMAN.gather_stats;  -- (fallback: DBMS_STATS.GATHER_SCHEMA_STATS('SYSMAN'))" >&2
    echo "[dry-run] (reversible: optimizer stats are restorable via DBMS_STATS.RESTORE_SCHEMA_STATS)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed SYSMAN stats-gather plan; changed nothing"
    exit "$EX_OK"
  fi
  if ! connect_db "$SKILL" "$TASK" "$stats_sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "SYSMAN repository stats gather failed"
    exit "$EX_GENERAL"
  fi
  # Postcheck: recent stats exist for at least one SYSMAN table.
  stats_fresh() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) FROM dba_tab_statistics WHERE owner='SYSMAN' AND last_analyzed > SYSDATE - 1;" 2>/dev/null | grep -Eq '[1-9]'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "fresh SYSMAN stats present (<1d)" -- stats_fresh; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false repo_stats_gathered 1
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "SYSMAN repository optimizer stats gathered (restorable from history)"
  exit "$EX_OK"
}

# ---- pause / resume: SYSMAN repository DBMS_SCHEDULER collection jobs ----------
# Reversible pair: pause<->resume. Idempotent on both ends.
repo_jobs_enabled_count() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='TRUE';" 2>/dev/null | tr -dc '0-9'
}

do_pause() {
  local sql="BEGIN
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='TRUE') LOOP
    BEGIN DBMS_SCHEDULER.DISABLE('SYSMAN.'||j.job_name, force=>TRUE); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END;
/"
  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] would DISABLE all enabled SYSMAN DBMS_SCHEDULER jobs (repository collection pause)." >&2
    echo "[dry-run] (reversible: '$(basename "$0") resume --execute' re-enables them)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed repository-pause plan; changed nothing"
    exit "$EX_OK"
  fi
  local before; before="$(repo_jobs_enabled_count)"; before="${before:-0}"
  if [ "$before" = "0" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "no enabled SYSMAN jobs; nothing to pause (idempotent noop)"
    exit "$EX_OK"
  fi
  if ! connect_db "$SKILL" "$TASK" "$sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "repository pause (disable SYSMAN jobs) failed"
    exit "$EX_GENERAL"
  fi
  paused_ok() { [ "$(repo_jobs_enabled_count)" = "0" ]; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "all SYSMAN jobs disabled" -- paused_ok; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false repo_jobs_paused "$before"
  log_event "$SKILL" "$TASK" "$TIER" false ok paused="$before" -- "repository collection paused (resume to reverse)"
  exit "$EX_OK"
}

do_resume() {
  local sql="BEGIN
  FOR j IN (SELECT job_name FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='FALSE') LOOP
    BEGIN DBMS_SCHEDULER.ENABLE('SYSMAN.'||j.job_name); EXCEPTION WHEN OTHERS THEN NULL; END;
  END LOOP;
END;
/"
  if [ "$ODB_DRY_RUN" = "true" ]; then
    echo "[dry-run] would ENABLE all disabled SYSMAN DBMS_SCHEDULER jobs (repository collection resume)." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop -- "dry-run: printed repository-resume plan; changed nothing"
    exit "$EX_OK"
  fi
  local disabled
  disabled="$(connect_db "$SKILL" "$TASK" "SELECT COUNT(*) FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='FALSE';" 2>/dev/null | tr -dc '0-9')"
  disabled="${disabled:-0}"
  if [ "$disabled" = "0" ]; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "no disabled SYSMAN jobs; nothing to resume (idempotent noop)"
    exit "$EX_OK"
  fi
  if ! connect_db "$SKILL" "$TASK" "$sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "repository resume (enable SYSMAN jobs) failed"
    exit "$EX_GENERAL"
  fi
  resumed_ok() {
    local d; d="$(connect_db "$SKILL" "$TASK" "SELECT COUNT(*) FROM dba_scheduler_jobs WHERE owner='SYSMAN' AND enabled='FALSE';" 2>/dev/null | tr -dc '0-9')"
    [ "${d:-1}" = "0" ]
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "no SYSMAN jobs left disabled" -- resumed_ok; then
    exit "$EX_POSTCHECK"
  fi
  emit_metric "$SKILL" "$TASK" "$TIER" false repo_jobs_resumed "$disabled"
  log_event "$SKILL" "$TASK" "$TIER" false ok resumed="$disabled" -- "repository collection resumed"
  exit "$EX_OK"
}

case "$ACTION" in
  status)        do_status ;;
  gather-stats)  do_gather_stats ;;
  pause)         do_pause ;;
  resume)        do_resume ;;
esac
