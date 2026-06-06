# =============================================================================
# Oracle DBA - Space & Storage Management : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a shrink, drop, ILM apply, or undo-tablespace switch -
# all of those are TIER 3, live in references/runbooks.md, and are human-driven
# (require_approval_token). Never schedule a destructive/structural action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-storage (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope, and that can run rman/adrci/sqlplus
#     (OS auth) on this host.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/space-storage-management
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily space & storage health report (T1, read-only) ---------------------
# Capacity/space observe surface (tablespaces, datafile headroom, top segments,
# ASM, FRA). Safe to run any time; feeds alerting/triage. Runs the read-only SQL
# through the wallet-backed saved connection dba_ai_conn (no creds on this line).
0 6 * * *  oracle  sql -S -L -name dba_ai_conn @$ODB_HOME/sql/space_overview.sql >> /var/log/oracle-dba/storage/cron_health.out 2>&1

# --- Archive log cleanup (T2) ------------------------------------------------
# RMAN crosscheck + bounded DELETE of archived logs that are applied-to-standby
# AND backed up, completed before now-1day. Refuses anything recovery-required.
0 */4 * * *  oracle  $ODB_HOME/scripts/archivelog_cleanup.sh --before-days 1 --execute >> /var/log/oracle-dba/storage/cron_arch.out 2>&1

# --- FRA space reclamation (T2) ----------------------------------------------
# RMAN crosscheck + DELETE EXPIRED + DELETE OBSOLETE within the configured
# retention policy. No-op when nothing is reclaimable. Never touches required files.
30 */6 * * *  oracle  $ODB_HOME/scripts/fra_reclaim.sh --execute >> /var/log/oracle-dba/storage/cron_fra.out 2>&1

# --- Diagnostic (ADR) + adump cleanup (T2) -----------------------------------
# Age-based ADRCI purge of trace/incident/cdump + prune of OS *.aud/*.trc files
# older than 30 days. Edit --audit-dir to your audit_file_dest. Idempotent.
15 3 * * *  oracle  $ODB_HOME/scripts/diag_cleanup.sh --age-days 30 --audit-dir /u01/app/oracle/admin/CDB/adump --execute >> /var/log/oracle-dba/storage/cron_diag.out 2>&1

# --- Listener log rotation (T2) ----------------------------------------------
# Copy+truncate the text listener log when it exceeds 100MB; keep gzipped
# rotations for 30 days. Edit the path to your listener log. No-op below threshold.
20 3 * * 0  oracle  $ODB_HOME/scripts/log_rotate.sh --log-file /u01/app/oracle/diag/tnslsnr/$(hostname -s)/listener/trace/listener.log --max-mb 100 --keep-days 30 --execute >> /var/log/oracle-dba/storage/cron_lsnrlog.out 2>&1

# --- Alert log rotation (T2) -------------------------------------------------
# Same copy+truncate for the legacy text alert_<SID>.log. The ADR XML alert log
# is handled by the ADRCI purge above. Edit the path to your alert log.
25 3 * * 0  oracle  $ODB_HOME/scripts/log_rotate.sh --log-file /u01/app/oracle/diag/rdbms/cdb/CDB/trace/alert_CDB.log --max-mb 100 --keep-days 30 --execute >> /var/log/oracle-dba/storage/cron_alertlog.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): segment/datafile SHRINK, DROP
# DATAFILE / DROP TEMPFILE, ASM DROP DISK, storage-tiering / ILM (ADO) apply,
# undo-tablespace switch/replace. See references/runbooks.md (require_approval_token).
# T2 wrappers add/resize/autoextend/reorg/defrag are operator-initiated (a real
# storage change is a decision), so they are intentionally NOT on a timer here.
# =============================================================================
