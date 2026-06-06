# =============================================================================
# Oracle DBA - Security, Encryption & Auditing : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs encryption/TDE setup, key rotation, network encryption,
# Data Redaction, VPD, Database Vault, AVDF, or CVE patch APPLY - all of that is
# TIER 3, lives in references/runbooks.md, and is human-driven (require_approval_token).
# Never schedule a Tier-3 action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this file
#     to /etc/cron.d/oracle-dba-security (system crontab: includes the user field
#     shown) or paste the lines (minus the user field) into `crontab -e` for the
#     oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope. Secrets come from the wallet only.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn any
#     line into a safe preview-only audit run.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/security-encryption-auditing
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily audit report (T1, read-only) --------------------------------------
# Surfaces enabled policies, top/privileged actions, and failed-action counts each
# morning. Read-only; no --execute.
0 7 * * *  oracle  $ODB_HOME/scripts/checks/audit_report.sh --days 1 --max-failed 50 >> /var/log/oracle-dba/security/cron_audit_report.out 2>&1

# --- Frequent failed-login / security-event review (T1, read-only) -----------
# Every 30 min so brute-force / privilege-escalation signals surface quickly.
*/30 * * * *  oracle  $ODB_HOME/scripts/checks/security_event_review.sh --days 1 --max-failed-logons 25 >> /var/log/oracle-dba/security/cron_security_events.out 2>&1

# --- Weekly CIS baseline assessment (T1, read-only) --------------------------
# Scores CIS-aligned controls (ctl_*=PASS|FAIL). --max-fail makes the job hard-fail
# (non-zero) if posture regresses past the threshold, for alerting.
30 6 * * 1  oracle  $ODB_HOME/scripts/checks/security_baseline_check.sh --max-fail 3 >> /var/log/oracle-dba/security/cron_baseline.out 2>&1

# --- Weekly sensitive-data discovery (T1, read-only, metadata-only) ----------
# Flags candidate sensitive columns + already-protected columns. Reads no PII.
0 5 * * 1  oracle  $ODB_HOME/scripts/checks/sensitive_data_discovery.sh >> /var/log/oracle-dba/security/cron_sensitive.out 2>&1

# --- Weekly privilege-analysis report (T1, read-only) ------------------------
# Reports USED vs UNUSED privileges for the named capture. Start the capture once
# with privilege_analysis.sh --action start (T2); review unused via runbook #priv-analysis.
15 6 * * 1  oracle  $ODB_HOME/scripts/checks/privilege_analysis_report.sh --capture APP_LEAST_PRIV >> /var/log/oracle-dba/security/cron_priv_report.out 2>&1

# --- Daily encryption / TDE posture (T1, read-only) --------------------------
# Confirms keystore is OPEN and reports encrypted objects. Reads no key material.
45 6 * * *  oracle  $ODB_HOME/scripts/checks/encryption_status_check.sh >> /var/log/oracle-dba/security/cron_encryption.out 2>&1

# --- Monthly CVE / patch-level assessment (T1, read-only) --------------------
# Reports RU level vs the latest Oracle CPU advisory + invalid registry components.
# Set ORACLE_HOME so opatch lsinventory runs; APPLY is T3 (runbook #cve-patch).
0 8 1 * *  oracle  ORACLE_HOME=$ORACLE_HOME $ODB_HOME/scripts/checks/cve_patch_assess.sh --oracle-home $ORACLE_HOME >> /var/log/oracle-dba/security/cron_cve_assess.out 2>&1

# --- Monthly bounded audit-trail purge (T2) ----------------------------------
# Removes ONLY audit records older than 90 days via DBMS_AUDIT_MGMT (retention floor
# 7d). Drop --execute to schedule a preview-only count instead.
0 2 1 * *  oracle  $ODB_HOME/scripts/purge_audit_trail.sh --before-days 90 --trail UNIFIED --execute >> /var/log/oracle-dba/security/cron_audit_purge.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): TDE setup, wallet/keystore management,
# TDE key rotation, network encryption, Data Redaction, VPD, Database Vault, AVDF,
# CVE patch APPLY, custom audit-policy CREATE, REVOKE of unused privileges, deep
# (content-based) sensitive-data discovery. See references/runbooks.md.
#
# configure_unified_audit.sh and harden_baseline.sh and privilege_analysis.sh are T2
# but intentionally NOT on a timer - they are targeted, change-controlled actions run
# by an operator with --execute, not recurring jobs.
# =============================================================================
