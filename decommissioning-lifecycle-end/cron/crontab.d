# =============================================================================
# Oracle DBA - Decommissioning & Lifecycle End : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here drops, purges, or destroys anything - DROP DATABASE, DROP USER, retention
# purge, and secure destruction are all TIER 3, live in references/runbooks.md, and are
# human-driven (require_approval_token). Never schedule a destruction.
#
# Most decommissioning steps are ONE-TIME (park, final backup, drop) and are NOT cron
# work; they are run by hand from a change ticket. The jobs below are the recurring,
# safe parts: read-only lifecycle reporting, and an optional periodic refresh of the
# retention ARCHIVE (logical export) while a database is being wound down.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this file
#     to /etc/cron.d/oracle-dba-decommission (system crontab; includes the user field)
#     or paste the lines (minus the user field) into `crontab -e` for the oracle
#     service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` (and the expdp wallet alias) is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn any
#     line into a safe preview-only run. Secrets come from the wallet only.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/decommissioning-lifecycle-end
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Weekly pre-decommission inventory snapshot (T1, read-only) --------------
# Captures identity/size/schemas/sessions/links/jobs/DG-role/last-backup so the
# retirement evidence trail is kept while a DB is being decommissioned. Read-only.
0 6 * * 1  oracle  $ODB_HOME/scripts/predecommission_inventory.sh >> /var/log/oracle-dba/decommission/cron_inventory.out 2>&1

# --- Weekly license / feature-usage evidence (T1, read-only) -----------------
# Documents which licensable options/features were in use so entitlements can be
# reclaimed at end of life. Read-only; reclamation itself is T3 (#license-reclaim).
15 6 * * 1  oracle  $ODB_HOME/scripts/license_inventory.sh >> /var/log/oracle-dba/decommission/cron_license.out 2>&1

# --- Weekly retention / archival compliance posture (T1, read-only) ----------
# Surfaces app data footprint, ILM/ADO policies, and Flashback Data Archive
# assignments for compliance sign-off. Enforcement/purge is T3 (#data-archival).
30 6 * * 1  oracle  $ODB_HOME/scripts/checks/retention_compliance.sh >> /var/log/oracle-dba/decommission/cron_retention.out 2>&1

# --- Weekly secure-destruction readiness assessment (T1, read-only) ----------
# Reports TDE keystore state + crypto-erase viability + datafile paths. Destroys
# nothing; the destruction itself is T3 (#secure-destruction).
45 6 * * 1  oracle  $ODB_HOME/scripts/checks/destruction_readiness.sh >> /var/log/oracle-dba/decommission/cron_destruction_ready.out 2>&1

# --- OPTIONAL: periodic retention ARCHIVE refresh (T2, reversible) -----------
# Only enable while actively winding a database down and you want a fresh logical
# archive on a cadence. Read-only on the live DB (writes a new dump; idempotent -
# re-running the same day no-ops). Drop --execute for a preview-only run.
# 0 2 * * 0  oracle  ODB_APPROVAL_TOKEN=  $ODB_HOME/scripts/archive_export.sh --directory ARCHIVE_DIR --mode full --compression METADATA_ONLY --execute >> /var/log/oracle-dba/decommission/cron_archive.out 2>&1

# =============================================================================
# NOT scheduled (one-time and/or TIER 3, human-driven only):
#   - Final pre-decommission backup (scripts/final_backup.sh) - one-time, run by hand
#     from the change ticket just before retirement.
#   - Park / orderly shutdown (scripts/park_database.sh) - one-time.
#   - Schema quarantine (scripts/schema_cleanup.sh) - run on demand during cleanup.
#   - DROP DATABASE / DROP USER / retention purge / secure destruction / license
#     reclamation - all TIER 3 (references/runbooks.md), require_approval_token.
# =============================================================================
