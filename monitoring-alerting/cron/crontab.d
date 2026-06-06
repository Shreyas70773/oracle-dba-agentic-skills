# =============================================================================
# Oracle DBA - Monitoring & Alerting : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only) checks. These NEVER mutate the database;
# they emit KEYVAL metrics + threshold findings to the canonical log and exit 0
# (availability exits non-zero on a real outage so a pager fires).
#
# NOT scheduled here (run on demand / event-driven, not on a timer):
#   - scripts/raise_ticket.sh        (T2) — invoked BY a check when it has a finding,
#                                     not on a clock; dedupe ledger prevents storms.
#   - scripts/tune_thresholds.sh     (T2) — human-judgement threshold edits.
#   - scripts/oem_agent_deploy.sh    (T2) — one-off when onboarding a host.
#   - scripts/monitoring_template_setup.sh (T2) — one-off metric-extension setup.
#   - Everything in references/runbooks.md (T3) — human-driven, approval-gated.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then copy this file to
#     /etc/cron.d/oracle-dba-monitoring (system crontab: keep the `user` field) or
#     paste the lines (minus the user field) into `crontab -e` for the oracle account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope; ADRCI/lsnrctl/crsctl/srvctl need the
#     Grid/DB environment (ORACLE_HOME/ORACLE_SID or olsnodes-derived) sourced.
#   - Wire findings to alerting by tailing the log, or have each check call
#     scripts/raise_ticket.sh from a wrapper. Secrets come from the wallet only.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/monitoring-alerting
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin
LOGDIR=/var/log/oracle-dba/monitoring

# --- Availability: DB up/down + instance (T1) — every 2 min --------------------
# Exits non-zero on a real outage (pager signal); harmless to run frequently.
*/2 * * * *  oracle  $ODB_HOME/scripts/checks/check_db_instance.sh >> $LOGDIR/cron_db_instance.out 2>&1

# --- Listener status (T1) — every 5 min ----------------------------------------
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/check_listener.sh >> $LOGDIR/cron_listener.out 2>&1

# --- Data Guard transport/apply lag (T1) — every 5 min -------------------------
# Only meaningful on a DG topology; harmless (NA) on a standalone primary.
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/check_dataguard_lag.sh >> $LOGDIR/cron_dataguard_lag.out 2>&1

# --- RAC node & instance (T1) — every 5 min ------------------------------------
# Enable on RAC/GI hosts only. rac_monitor uses crsctl/srvctl (host op).
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/check_rac_instance.sh >> $LOGDIR/cron_rac_instance.out 2>&1
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/rac_monitor.sh >> $LOGDIR/cron_rac_monitor.out 2>&1

# --- Blocking locks (T1) — every 5 min -----------------------------------------
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/check_blocking_locks.sh >> $LOGDIR/cron_blocking_locks.out 2>&1

# --- Sessions / connections (T1) — every 10 min --------------------------------
*/10 * * * *  oracle  $ODB_HOME/scripts/checks/check_session_count.sh >> $LOGDIR/cron_session_count.out 2>&1

# --- Long-running queries (T1) — every 10 min ----------------------------------
*/10 * * * *  oracle  $ODB_HOME/scripts/checks/check_long_running_queries.sh >> $LOGDIR/cron_long_running.out 2>&1

# --- Alert log error scan (T1) — every 10 min ----------------------------------
# Rolling offset so each run scans only new alert-log content.
*/10 * * * *  oracle  $ODB_HOME/scripts/checks/check_alert_log.sh >> $LOGDIR/cron_alert_log.out 2>&1

# --- Space: tablespace / temp+undo / FRA / ASM (T1) — every 15 min -------------
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_tablespace_usage.sh >> $LOGDIR/cron_tablespace.out 2>&1
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_temp_undo_usage.sh >> $LOGDIR/cron_temp_undo.out 2>&1
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_fra_usage.sh >> $LOGDIR/cron_fra.out 2>&1
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_asm_diskgroup.sh >> $LOGDIR/cron_asm.out 2>&1

# --- Datafile / tablespace offline status (T1) — every 15 min ------------------
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_datafile_status.sh >> $LOGDIR/cron_datafile_status.out 2>&1

# --- Archive log generation rate (T1) — hourly ---------------------------------
0 * * * *  oracle  $ODB_HOME/scripts/checks/check_archivelog_rate.sh >> $LOGDIR/cron_archivelog_rate.out 2>&1

# --- Host CPU / memory / IO (T1) — every 5 min ---------------------------------
*/5 * * * *  oracle  $ODB_HOME/scripts/checks/check_host_resources.sh >> $LOGDIR/cron_host.out 2>&1

# --- Failed logins (T1) — every 15 min -----------------------------------------
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_failed_logins.sh >> $LOGDIR/cron_failed_logins.out 2>&1

# --- Scheduler / cron job failures (T1) — every 30 min -------------------------
*/30 * * * *  oracle  $ODB_HOME/scripts/checks/check_scheduler_jobs.sh >> $LOGDIR/cron_scheduler_jobs.out 2>&1

# --- Invalid objects (T1) — daily 06:30 ----------------------------------------
30 6 * * *  oracle  $ODB_HOME/scripts/checks/check_invalid_objects.sh >> $LOGDIR/cron_invalid_objects.out 2>&1

# --- Backup success/failure (T1) — daily 07:00 ---------------------------------
# Light surface check; deep backup work lives in the backup-and-recovery skill.
0 7 * * *  oracle  $ODB_HOME/scripts/checks/check_backup_health.sh >> $LOGDIR/cron_backup_health.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): Data Guard role transition,
# FRA-full reclaim, listener restart, RAC node/clusterware recovery.
# See references/runbooks.md (require_approval_token). Never schedule remediation.
# =============================================================================
