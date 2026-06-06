# =============================================================================
# Oracle DBA - Backup & Recovery : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a restore/recover - all recovery is TIER 3, lives in
# references/runbooks.md, and is human-driven (require_approval_token). Never
# schedule a recovery action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-backup (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` (and RMAN/Data Pump wallet aliases) is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/backup-and-recovery
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- RMAN persistent CONFIGURE (T2) ------------------------------------------
# Idempotent drift-correction of retention/parallelism/compression/encryption/
# autobackup, run just before the weekly full. Safe to repeat (CONFIGURE no-ops
# unchanged values). Set ODB_TOPOLOGY=data_guard on standby-aware hosts.
30 0 * * 0  oracle  $ODB_HOME/scripts/configure_rman.sh --execute >> /var/log/oracle-dba/backup/cron_configure.out 2>&1

# --- Weekly RMAN full / level-0 backup (T2) ----------------------------------
# Level-0 base for the incremental chain; run in the low-traffic window. On Data
# Guard add --standby to offload to the physical standby. --window-hours guards
# accidental double-runs.
0 1 * * 0  oracle  $ODB_HOME/scripts/rman_full_backup.sh --execute >> /var/log/oracle-dba/backup/cron_full.out 2>&1

# --- Nightly RMAN incremental level-1 backup (T2) ----------------------------
# Level-1 (differential) on the six non-full nights. For near-instant restore
# use --iub (incrementally-updated image copy) instead of --level 1.
0 1 * * 1-6  oracle  $ODB_HOME/scripts/rman_incremental_backup.sh --execute --level 1 >> /var/log/oracle-dba/backup/cron_incr.out 2>&1

# --- Frequent archivelog backup every 30 min (T2) ----------------------------
# Bounds redo loss (RPO) and relieves FRA pressure; --delete-input only removes
# logs already backed up per the deletion policy. On Data Guard add --standby.
*/30 * * * *  oracle  $ODB_HOME/scripts/rman_archivelog_backup.sh --execute --delete-input >> /var/log/oracle-dba/backup/cron_arch.out 2>&1

# --- Daily catalog resync (T2) -----------------------------------------------
# Keeps the recovery catalog current with controlfile metadata. ONLY enable if a
# recovery catalog is used (requires ODB_RMAN_CATALOG wallet alias in this env).
15 6 * * *  oracle  ODB_RMAN_CATALOG=$ODB_RMAN_CATALOG $ODB_HOME/scripts/catalog_maintenance.sh --action resync --execute >> /var/log/oracle-dba/backup/cron_catalog.out 2>&1

# --- Daily backup status monitoring (T1, read-only) --------------------------
# Run shortly after the nightly backup window so stale/failed-job findings
# surface every morning before business hours. Read-only; no --execute.
0 7 * * *  oracle  $ODB_HOME/scripts/checks/check_backup_status.sh --max-db-age-hours 26 --max-arch-age-hours 4 >> /var/log/oracle-dba/backup/cron_status.out 2>&1

# --- Weekly crosscheck + delete obsolete/expired within retention (T2) -------
# Off-peak reconcile + prune of ONLY OBSOLETE/EXPIRED within the configured
# retention policy. Drop --execute to schedule a preview-only audit instead.
30 5 * * 0  oracle  $ODB_HOME/scripts/crosscheck_delete.sh --scope both --device all --execute >> /var/log/oracle-dba/backup/cron_crosscheck.out 2>&1

# --- Weekly backup validation (T2, non-destructive but I/O-heavy) ------------
# RESTORE DATABASE VALIDATE CHECK LOGICAL proves restorability without restoring.
# Schedule on a low-load window.
0 3 * * 6  oracle  $ODB_HOME/scripts/validate_backup.sh --mode database --check-logical --execute >> /var/log/oracle-dba/backup/cron_validate.out 2>&1

# --- Nightly schema-level Data Pump export (T2, logical backup) --------------
# Logical backups complement the physical RMAN backups; --flashback-time now
# gives a consistent export. Idempotent: re-running the same day no-ops.
30 1 * * *  oracle  $ODB_HOME/scripts/datapump_export.sh --directory DATA_PUMP_DIR --mode schemas --schemas HR,SALES --compression METADATA_ONLY --flashback-time now --execute >> /var/log/oracle-dba/backup/cron_datapump_export.out 2>&1

# --- Weekly full Data Pump export (T2, whole-DB logical safety copy) ----------
# Aids cross-version/cross-platform moves and object-level recovery. PARALLEL>1
# emits %U dump files. Prune old dumps on the DIRECTORY filesystem separately.
0 2 * * 0  oracle  $ODB_HOME/scripts/datapump_export.sh --directory DATA_PUMP_DIR --mode full --parallel 4 --compression METADATA_ONLY --execute >> /var/log/oracle-dba/backup/cron_datapump_full.out 2>&1

# --- Daily restore-point inventory (T1, read-only) ---------------------------
# Surfaces lingering GUARANTEED restore points before they fill the FRA and stall
# the database. Drops remain manual (T2 + --confirm-drop) by design.
15 6 * * *  oracle  $ODB_HOME/scripts/restore_point.sh list >> /var/log/oracle-dba/backup/cron_restore_point_list.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): PITR, table/media/block recovery,
# TSPITR, DR restore, cross-platform CONVERT, DELETE FORCE, CREATE/DROP CATALOG.
# See references/runbooks.md. Only the read-only RESTORE...VALIDATE/PREVIEW part
# of a DR drill is safe to schedule (covered by validate_backup above).
# =============================================================================
