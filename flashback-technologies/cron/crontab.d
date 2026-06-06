# =============================================================================
# Oracle DBA - Flashback Technologies : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) jobs only. The mutating T2 flashback operations
# (Flashback Table, Flashback Drop undrop, Flashback Transaction backout,
# restore-point create/drop, FDA setup) are INCIDENT-DRIVEN: each needs an
# operator-supplied target (SCN/timestamp/restore point/XID/name) and runs once,
# under --execute, by a human. They are NOT scheduled. FLASHBACK DATABASE and the
# DB-wide structural toggles are TIER 3 (references/runbooks.md) and are NEVER
# scheduled.
#
# What IS scheduled here is read-only T1 monitoring that surfaces flashback
# capacity/inventory problems BEFORE they bite:
#   * lingering GUARANTEED restore points that can fill the FRA and stall the DB,
#   * the flashback DB window (how far back FLASHBACK DATABASE could go),
#   * recyclebin contents (undrop candidates / space),
#   * Flashback Data Archive configuration and archive-enabled tables.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-flashback (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope. Secrets come from the wallet only -
#     never put credentials in this file.
#   - These are T1 read-only: there is no --execute and nothing is changed.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/flashback-technologies
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily restore-point + flashback-window inventory (T1, read-only) --------
# Surfaces lingering GUARANTEED restore points (FRA pressure) and prints the
# FLASHBACK DATABASE window (oldest_flashback_time / size). Drops remain manual
# (T2 + --confirm-drop) by design.
15 6 * * *  oracle  $ODB_HOME/scripts/restore_point.sh list >> /var/log/oracle-dba/flashback/cron_restore_point_list.out 2>&1

# --- Daily recyclebin inventory (T1, read-only) ------------------------------
# Lists dropped objects still available for Flashback Drop (undrop candidates)
# and their space. Undrop itself stays manual/incident-driven (T2 + --execute).
20 6 * * *  oracle  $ODB_HOME/scripts/flashback_drop.sh list >> /var/log/oracle-dba/flashback/cron_recyclebin_list.out 2>&1

# --- Daily Flashback Data Archive status (T1, read-only) ---------------------
# Reports configured archives, backing tablespaces/quota/retention, and which
# tables are archive-enabled - so FDA growth/retention drift is caught early.
25 6 * * *  oracle  $ODB_HOME/scripts/fda.sh status >> /var/log/oracle-dba/flashback/cron_fda_status.out 2>&1

# =============================================================================
# NOT scheduled (incident-driven T2, human-run once with --execute):
#   flashback_table.sh, flashback_drop.sh undrop, flashback_transaction.sh
#   backout, restore_point.sh create|drop, fda.sh setup.
# NOT scheduled (TIER 3, human-driven only): FLASHBACK DATABASE, enable/disable
#   FLASHBACK DATABASE, DB-wide supplemental logging. See references/runbooks.md.
# =============================================================================
