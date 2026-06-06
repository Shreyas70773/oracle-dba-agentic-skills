# =============================================================================
# Oracle DBA - Enterprise Manager (OEM) / Tooling : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs an OEM/Cloud Control upgrade or destructive repository
# operation - all of those are TIER 3, live in references/runbooks.md, and are
# human-driven (require_approval_token). Never schedule an upgrade or a repo drop.
#
# Most OEM operations are EVENT-DRIVEN, not scheduled: target add/remove/relocate,
# agent sync, blackout create/stop, and template create/apply/delete run on demand
# (planned maintenance, onboarding, drift correction) - so they are NOT cron jobs.
# The genuinely periodic OEM work is repository monitoring + repository stats.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-oem (system crontab: includes the user field
#     shown) or paste the lines (minus the user field) into `crontab -e` for the
#     oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope; emctl jobs must run on the OMS host
#     with an out-of-band emctl/emcli session.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/enterprise-manager-oem-tooling
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily OEM repository status (T1, read-only) -----------------------------
# OMS middle-tier status (emctl) + read-only repository-health probe via
# dba_ai_conn. Surfaces a down OMS, loader backlog, or SYSAUX/MGMT pressure each
# morning before business hours. Read-only; no --execute. Run on the OMS host.
0 7 * * *  oracle  $ODB_HOME/scripts/repository_admin.sh status >> /var/log/oracle-dba/oem/cron_repo_status.out 2>&1

# --- Daily OEM repository inventory report (T1, read-only) -------------------
# Inventories managed targets, agents, blackouts and templates from the SYSMAN
# MGMT$ views via dba_ai_conn. Underpins drift detection for the emcli wrappers.
15 7 * * *  oracle  sql -S -L -name dba_ai_conn @$ODB_HOME/sql/repository_dictionary.sql >> /var/log/oracle-dba/oem/cron_repo_inventory.out 2>&1

# --- Weekly SYSMAN repository optimizer-stats gather (T2) ---------------------
# Keeps the repository's optimizer stats fresh so console/reporting SQL stays fast
# and the loader keeps up. Reversible (stats restorable from history) and
# re-runnable. Drop --execute to preview only. Run where dba_ai_conn can see SYSMAN.
30 2 * * 0  oracle  $ODB_HOME/scripts/repository_admin.sh gather-stats --execute >> /var/log/oracle-dba/oem/cron_repo_stats.out 2>&1

# =============================================================================
# NOT scheduled (event-driven, run on demand): target add/remove/relocate, agent
# sync, blackout create/stop, monitoring template export/create/apply/delete,
# repository pause/resume. Use scripts/manage_*.sh / repository_admin.sh as needed.
#
# NOT scheduled (TIER 3, human-driven only): OEM/Cloud Control upgrade, repository
# DB upgrade, OMS/repository DR, and destructive repository admin (DROP SYSMAN,
# AQ reset, purge redesign, repo move). See references/runbooks.md.
# =============================================================================
