# =============================================================================
# Oracle DBA - Job Scheduling & Automation : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here drops/recreates a scheduler object or forces a job run; those are
# TIER 3 (references/runbooks.md, human-driven, require_approval_token). The T2
# create/reschedule wrappers are NOT scheduled here by default - object lifecycle
# is an operator-initiated change, not a recurring cron task. Only MONITORING is
# scheduled. The few T2 lines below are commented-out templates you opt into.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-jobs (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/job-scheduling-automation
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- DBMS_SCHEDULER job monitoring (T1, read-only) ---------------------------
# Surfaces BROKEN jobs and FAILED runs in the last 24h. Run a few times a day so
# job failures are caught quickly. Read-only; no --execute. Tune thresholds with
# --max-broken / --max-failed-runs.
0 */4 * * *  oracle  $ODB_HOME/scripts/checks/check_scheduler_jobs.sh --max-broken 0 --max-failed-runs 0 >> /var/log/oracle-dba/jobs/cron_scheduler_monitor.out 2>&1

# --- OS cron / scheduled-job monitoring (T1, read-only, no DB needed) ---------
# Inspects host cron sources + scans oracle-dba structured logs for scheduled
# wrapper runs that ended outcome=fail|blocked in the lookback window. Works even
# when the DB is down. Use --expect-pattern to assert an expected job is scheduled.
30 7 * * *  oracle  $ODB_HOME/scripts/checks/check_cron_jobs.sh --lookback-hours 24 --max-failures 0 >> /var/log/oracle-dba/jobs/cron_os_monitor.out 2>&1

# --- Job chain inventory (T1, read-only) -------------------------------------
# Daily fleet-wide chain/steps/rules snapshot for drift detection.
45 7 * * *  oracle  $ODB_HOME/scripts/configure_chain.sh status >> /var/log/oracle-dba/jobs/cron_chain_status.out 2>&1

# =============================================================================
# OPT-IN T2 TEMPLATES (commented out; object lifecycle is operator-initiated)
# Uncomment + set --execute ONLY for a recurring, well-understood change. Each is
# idempotent (no-op when already in the desired state) and dry-run by default.
# =============================================================================
# Re-enable a known-flaky job AFTER its root cause is permanently fixed (rare):
#0 6 * * *  oracle  $ODB_HOME/scripts/job_failure.sh remediate --owner HR --name LOAD_FACTS --execute >> /var/log/oracle-dba/jobs/cron_remediate.out 2>&1
# Enforce a job's schedule (drift-correct repeat_interval to a known standard):
#15 6 * * *  oracle  $ODB_HOME/scripts/reschedule_job.sh --owner HR --name LOAD_FACTS --interval 'FREQ=DAILY;BYHOUR=2' --execute >> /var/log/oracle-dba/jobs/cron_reschedule.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): DROP_JOB / DROP_CHAIN / DROP_PROGRAM,
# DROP_SCHEDULER_CREDENTIAL, forced RUN_JOB of a destructive job, purging job logs
# beyond policy. See references/runbooks.md (require_approval_token).
# =============================================================================
