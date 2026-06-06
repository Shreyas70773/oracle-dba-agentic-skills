# =============================================================================
# Oracle DBA - Capacity Planning & Reporting : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only reports) and the ONE T2 (reversible, additive,
# dry-run-default) space-metrics capture. NOTHING here provisions anything or runs
# DDL - all PROVISIONING and repository creation is TIER 3, lives in
# references/runbooks.md, and is human-driven (require_approval_token). Never
# schedule a provisioning action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-capacity (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - The T2 capture requires --execute (dry-run is the default); drop --execute to
#     turn it into a safe preview-only run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/capacity-planning-reporting
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily space-metrics capture (T2, additive — the only mutating job) -------
# MERGEs one row/tablespace for today into CPR_SPACE_SNAPSHOT (idempotent on
# snap_day+tablespace_name). No-ops if the repo table is absent (create it once
# via runbook #metrics-repo). Run before the forecast/report jobs so they see the
# latest point. Drop --execute for a preview-only run.
10 6 * * *  oracle  $ODB_HOME/scripts/capture_space_snapshot.sh --execute >> /var/log/oracle-dba/capacity/cron_capture.out 2>&1

# --- Daily status report (T1, read-only) --------------------------------------
# Morning operational + capacity snapshot; surfaces tablespace/FRA pressure,
# sev-1 alert-log errors and blocked sessions as findings.
30 6 * * *  oracle  $ODB_HOME/scripts/checks/run_report.sh --report status >> /var/log/oracle-dba/capacity/cron_status.out 2>&1

# --- Daily resource utilization report (T1, read-only) ------------------------
# CPU/memory/IO/sessions; raises a finding when sessions near the configured limit.
35 6 * * *  oracle  $ODB_HOME/scripts/checks/run_report.sh --report resource >> /var/log/oracle-dba/capacity/cron_resource.out 2>&1

# --- Weekly space usage trend report (T1, read-only) --------------------------
# Alloc vs used vs ceiling per tablespace + GB/day slope (repo if present, else AWR).
0 7 * * 1  oracle  $ODB_HOME/scripts/checks/run_report.sh --report space-trend >> /var/log/oracle-dba/capacity/cron_space_trend.out 2>&1

# --- Weekly growth forecast (T1, read-only, L3) -------------------------------
# OLS slope / R^2 / days-to-full per tablespace; finding when any forecast to fill
# within --warn-days-full. Best signal once the daily capture has built history.
10 7 * * 1  oracle  $ODB_HOME/scripts/checks/run_report.sh --report forecast --warn-days-full 60 >> /var/log/oracle-dba/capacity/cron_forecast.out 2>&1

# --- Weekly capacity recommendation (T1, read-only ADVICE, L3) ----------------
# Prioritised CRIT/WARN list across SPACE/SESSIONS/FRA/MEMORY. Advice only — acting
# on it is T3 (#capacity-provision + approval token). Finding when count > 0.
20 7 * * 1  oracle  $ODB_HOME/scripts/checks/run_report.sh --report recommendation >> /var/log/oracle-dba/capacity/cron_recommendation.out 2>&1

# --- Monthly SLA / uptime report (T1, read-only) ------------------------------
# Availability vs target over the SLA window (MTTR proxy; wire #sla-source for
# audited figures). Runs on the 1st of each month.
0 8 1 * *  oracle  $ODB_HOME/scripts/checks/run_report.sh --report sla >> /var/log/oracle-dba/capacity/cron_sla.out 2>&1

# --- Monthly chargeback / showback report (T1, read-only, L3) -----------------
# Per-PDB or per-schema storage+compute cost (CPR_RATE_CARD if present, else inline
# rates). Runs on the 1st of each month.
30 8 1 * *  oracle  $ODB_HOME/scripts/checks/run_report.sh --report chargeback >> /var/log/oracle-dba/capacity/cron_chargeback.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): metrics-repo / chargeback-repo DDL,
# capacity provisioning (add datafile / grow FRA / raise sessions / add CPU/mem/
# node), SLA source wiring. See references/runbooks.md. The reports RECOMMEND;
# humans (with an approval token) provision.
# =============================================================================
