# =============================================================================
# Oracle DBA - Provisioning, Installation & Configuration : Linux cron
# (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# Most provisioning work is ONE-TIME setup (installs, CREATE DATABASE, PDB create,
# listener/tns setup) and is NOT scheduled. The recurring value here is DRIFT
# DETECTION and inventory: parameter-baseline drift, tnsping connectivity, PDB/ASM
# status. NOTHING here installs software, creates/drops a database, or changes a
# character set/block size - all of that is TIER 3 in references/runbooks.md and is
# human-driven (require_approval_token). Never schedule a T3 action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then copy this file to
#     /etc/cron.d/oracle-dba-provisioning (system crontab: includes the user field)
#     or paste the lines (minus the user field) into `crontab -e` for the oracle
#     service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - T2 jobs require --execute (dry-run is the default); the only T2 job below is a
#     PREVIEW-ONLY baseline check, intentionally left WITHOUT --execute so it audits
#     without changing anything. `apply` is run by a human under change control.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/provisioning-installation-configuration
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily parameter-baseline DRIFT report (T1, read-only) -------------------
# Reports running+spfile vs the fleet baseline manifest. Surfaces config drift before
# it bites. APPLY remains manual (T2 + --execute) under change control by design.
30 6 * * *  oracle  $ODB_HOME/scripts/parameter_baseline.sh check --manifest $ODB_HOME/references/parameter_baseline.example.conf >> /var/log/oracle-dba/provisioning/cron_param_baseline_check.out 2>&1

# --- Daily PDB inventory / open-state report (T1, read-only) -----------------
# Catches PDBs that failed to auto-open or lost SAVE STATE after a restart.
45 6 * * *  oracle  $ODB_HOME/scripts/pdb_create.sh --status >> /var/log/oracle-dba/provisioning/cron_pdb_status.out 2>&1

# --- Hourly tnsnames / connectivity check (T1, read-only) --------------------
# tnsping all configured aliases; flags a broken alias / down listener early.
0 * * * *  oracle  $ODB_HOME/scripts/tnsnames_configure.sh check >> /var/log/oracle-dba/provisioning/cron_tnsping.out 2>&1

# --- Daily listener status (T1, read-only) -----------------------------------
# Confirms the default listener is up and listening on its endpoint.
15 6 * * *  oracle  $ODB_HOME/scripts/listener_configure.sh --name LISTENER --status >> /var/log/oracle-dba/provisioning/cron_listener_status.out 2>&1

# --- Daily ASM disk group status (T1, read-only) -----------------------------
# Only enable on hosts with Grid Infrastructure / +ASM in scope (ORACLE_SID=+ASM,
# SYSASM OS group). Reports disk group state/space and any in-flight rebalance.
20 6 * * *  oracle  ORACLE_SID=+ASM $ODB_HOME/scripts/asm_diskgroup.sh status >> /var/log/oracle-dba/provisioning/cron_asm_status.out 2>&1

# --- OPTIONAL weekly baseline PREVIEW of apply (T2, dry-run, changes nothing) -
# Shows what `apply` WOULD change (no --execute). Useful as a standing audit of how
# far the fleet has drifted. Add --execute ONLY under change control, never in cron.
0 7 * * 0  oracle  $ODB_HOME/scripts/parameter_baseline.sh apply --manifest $ODB_HOME/references/parameter_baseline.example.conf >> /var/log/oracle-dba/provisioning/cron_param_baseline_preview.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): RDBMS/Grid binary installation,
# custom CREATE DATABASE, character-set/NLS change, block-size/storage design,
# ASM add/drop disk + rebalance + DROP DISKGROUP, DROP DATABASE, DROP PDB,
# fixed-user database-link passwords. See references/runbooks.md.
# DBCA CDB creation and PDB creation are one-time T2 actions run by an operator,
# not scheduled.
# =============================================================================
