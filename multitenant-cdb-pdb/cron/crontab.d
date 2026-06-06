# =============================================================================
# Oracle DBA - Multitenant (CDB / PDB) : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a structural operation (relocate / plug / drop / app
# container) - all of those are TIER 3, live in references/runbooks.md, and are
# human-driven (require_approval_token). Never schedule a T3 action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-multitenant (system crontab: includes the
#     user field) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/multitenant-cdb-pdb
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- PDB status monitoring (T1, read-only) -----------------------------------
# Every 15 min: surfaces PDBs not READ WRITE, RESTRICTED PDBs, and unresolved
# plug-in violations as metrics + findings. Read-only; never --execute.
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_pdb_status.sh --max-restricted 0 --max-violations 0 >> /var/log/oracle-dba/multitenant/cron_pdb_status.out 2>&1

# --- Ensure critical PDBs are OPEN READ WRITE (T2) ---------------------------
# Self-healing: re-open any user PDB that drifted closed (e.g. after a restart
# where state was not saved). Idempotent (already-open PDB -> no-op). Restrict to
# specific PDBs in production rather than ALL if some must stay READ ONLY/closed.
# 05:50 daily, before business hours. Drop --execute for a preview-only audit.
50 5 * * *  oracle  $ODB_HOME/scripts/pdb_open_close.sh --pdb ALL --action open --open-mode "READ WRITE" --execute >> /var/log/oracle-dba/multitenant/cron_pdb_open.out 2>&1

# --- Persist open-mode of all open PDBs across CDB restart (T2) ---------------
# Saves the CURRENT mode so a CDB bounce re-opens PDBs automatically. Idempotent
# (already-saved -> no-op). Runs after the open job above. On Data Guard run on
# the PRIMARY only.
55 5 * * *  oracle  $ODB_HOME/scripts/save_pdb_state.sh --pdb ALL --action save --execute >> /var/log/oracle-dba/multitenant/cron_pdb_save_state.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): PDB relocation, plug, drop,
# application container install/upgrade/sync, drop lockdown profile.
# See references/runbooks.md. T2 clone / unplug / CDB resource plan / lockdown
# changes are on-demand operator actions (run with --execute when needed), not
# scheduled, because they are intentional one-off changes rather than periodic.
# =============================================================================
