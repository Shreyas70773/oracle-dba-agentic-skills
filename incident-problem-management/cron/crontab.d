# =============================================================================
# Oracle DBA - Incident & Problem Management : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here kills a session, restarts an instance/clusterware, takes a hanganalyze/
# systemstate dump, applies a patch, or works an SR - all of those are TIER 3, live in
# references/runbooks.md, and are human-driven (require_approval_token). Never schedule a
# T3 action.
#
# Most incident tasks are EVENT-DRIVEN (triage/ack, escalate, listener restart, AHF/TFA
# collection, SR logging, KEDB docs) and are NOT scheduled - they run on demand when an
# incident arrives. The few jobs below are proactive read-only sweeps that surface
# problems early.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this file to
#     /etc/cron.d/oracle-dba-incident (system crontab: includes the user field shown) or
#     paste the lines (minus the user field) into `crontab -e` for the oracle service
#     account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/incident-problem-management
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Hourly hang / deadlock sweep (T1, read-only) ----------------------------
# Surfaces a suspected hang or long blocking chain between blocking-lock alerts.
# It never kills or dumps; a finding routes the operator to runbooks.md#hang-deadlock.
0 * * * *  oracle  $ODB_HOME/scripts/hang_deadlock_analyze.sh --block-secs 120 >> /var/log/oracle-dba/incident/cron_hang.out 2>&1

# --- Daily internal-error scan (T1, read-only) -------------------------------
# Broad scan for ORA-00600/07445 and other critical alert-log errors in the last
# 30 days; flags internal errors and points at runbooks.md#ora-600-7445. Read-only.
20 7 * * *  oracle  $ODB_HOME/scripts/ora_error_diagnose.sh >> /var/log/oracle-dba/incident/cron_ora_scan.out 2>&1

# --- Daily incident-investigation correlation (T1, read-only) ----------------
# Morning timeline of the last 24h (alert log, ADR incidents, ASH top waits/SQL,
# changed params) so overnight events are reviewed before business hours. ASH needs
# the Diagnostics Pack.
30 7 * * *  oracle  $ODB_HOME/scripts/incident_investigation.sh --window-hours 24 >> /var/log/oracle-dba/incident/cron_investigation.out 2>&1

# =============================================================================
# NOT scheduled (event-driven T1/T2): incident_triage (ack), escalate_incident,
# service_restart (listener), collect_diagnostics (AHF/TFA), sr_log, kedb_document.
# NOT scheduled (TIER 3, human-driven only): instance/clusterware restart, kill session,
# hanganalyze/systemstate dump, RCA writeup, ORA-00600/07445 remediation, working an SR,
# performance war-room. See references/runbooks.md.
# =============================================================================
