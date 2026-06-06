# =============================================================================
# Oracle DBA - Routine Maintenance : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a structural change - partition DROP/SPLIT/MERGE/EXCHANGE,
# index DROP/UNUSABLE/partition-rebuild, and segment reorg are TIER 3, live in
# references/runbooks.md, and are human-driven (require_approval_token). Never
# schedule a structural action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-routine-maintenance (system crontab: includes
#     the user field shown) or paste the lines (minus the user field) into
#     `crontab -e` for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope (and whose adrci sees the ADR homes).
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Secrets come from the wallet only - never put credentials in this file.
#   - Run AWR/audit/stats purges on the PRIMARY only (a standby is read-only).
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/routine-maintenance
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily health-check report (T1, read-only) -------------------------------
# Surfaces invalid objects, tablespace pressure, recyclebin, alerts and DG lag
# every morning. Read-only; no --execute. Safe on a standby too.
0 7 * * *  oracle  $ODB_HOME/scripts/checks/health_check.sh >> /var/log/oracle-dba/routine-maintenance/cron_health.out 2>&1

# --- Daily recompile of invalid objects (T2) ---------------------------------
# Clears INVALID objects (e.g. after nightly batch/DDL). No-op if none invalid.
30 5 * * *  oracle  $ODB_HOME/scripts/recompile_invalid.sh --execute >> /var/log/oracle-dba/routine-maintenance/cron_recompile.out 2>&1

# --- Weekly ADR trace/alert/incident purge (T2, host op) ---------------------
# adrci age-based purge: TRACE/CDUMP >30d, ALERT/INCIDENT >90d. Never touches the
# database or current incidents; idempotent.
0 3 * * 0  oracle  $ODB_HOME/scripts/purge_trace_logs.sh --trace-age-days 30 --alert-age-days 90 --execute >> /var/log/oracle-dba/routine-maintenance/cron_adrpurge.out 2>&1

# --- Weekly recyclebin purge (T2) --------------------------------------------
# Reclaims space pinned by already-dropped objects (current schema scope). Use
# --scope dba to span all schemas (needs the privilege). No-op if empty.
30 3 * * 0  oracle  $ODB_HOME/scripts/purge_recyclebin.sh --scope user --execute >> /var/log/oracle-dba/routine-maintenance/cron_recyclebin.out 2>&1

# --- Weekly optimizer stats-history purge (T2, PRIMARY only) -----------------
# Reclaims SYSAUX from WRI$_OPTSTAT_* beyond retention; never purges inside the
# retention window (the RESTORE_TABLE_STATS buffer stays safe).
45 3 * * 0  oracle  $ODB_HOME/scripts/stats_history_purge.sh --action purge --retention-days 31 --execute >> /var/log/oracle-dba/routine-maintenance/cron_statspurge.out 2>&1

# --- Monthly Unified audit-trail purge (T2, PRIMARY only) --------------------
# Bounded purge of audit older than 90d (last-archive-timestamp bounded; cannot
# remove audit newer than the window). Adjust retention to your compliance policy.
0 4 1 * *  oracle  $ODB_HOME/scripts/audit_trail_purge.sh --retention-days 90 --trail-type AUDIT_TRAIL_UNIFIED --execute >> /var/log/oracle-dba/routine-maintenance/cron_auditpurge.out 2>&1

# --- Daily materialized-view refresh (T2) - EXAMPLE, enable per MV -----------
# Refresh a specific MV outside any automatic refresh group. One line per MV.
# 15 2 * * *  oracle  $ODB_HOME/scripts/mview_refresh.sh --owner APP --name SALES_MV --method ? --execute >> /var/log/oracle-dba/routine-maintenance/cron_mview.out 2>&1

# --- Monthly partition pre-create (T2, ADD only) - EXAMPLE, enable per table -
# Pre-create next month's range partition ahead of incoming data. ADD only;
# SPLIT/MERGE/DROP/EXCHANGE are T3 (runbooks.md#partition-structural).
# 0 1 25 * *  oracle  $ODB_HOME/scripts/partition_maintenance.sh --owner APP --table SALES --name P_NEXT --high-value "TO_DATE('2026-08-01','YYYY-MM-DD')" --execute >> /var/log/oracle-dba/routine-maintenance/cron_partition.out 2>&1

# NOTE: index coalesce/rebuild and sequence-cache tuning are targeted, ad-hoc T2
# tasks (per named object); they are intentionally NOT scheduled here. Run them on
# demand via scripts/index_maintenance.sh / scripts/sequence_maintenance.sh.

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): partition DROP/SPLIT/MERGE/EXCHANGE,
# index DROP/UNUSABLE/partition-rebuild, segment/table reorg & shrink.
# See references/runbooks.md (require_approval_token).
# =============================================================================
