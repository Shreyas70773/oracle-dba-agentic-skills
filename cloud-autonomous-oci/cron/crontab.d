# =============================================================================
# Oracle DBA - Cloud / Autonomous (OCI) : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here provisions/migrates/scales-down/terminates - those are TIER 3
# (references/runbooks.md, human-driven, require_approval_token) or one-shot T2
# provisioning that is NOT a recurring job. Never schedule a recovery/migration.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-cloud-oci (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope, AND whose OCI CLI auth is configured
#     (~/.oci/config or OCI_CLI_AUTH=instance_principal). Secrets come from the
#     wallet / OCI Vault only - never put credentials in this file.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only audit run.
#   - Set ODB_ADB_OCID so the monitoring jobs also query the OCI control plane;
#     without it the in-DB section still runs and the control-plane part is skipped.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/cloud-autonomous-oci
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin
# ODB_ADB_OCID=ocid1.autonomousdatabase.oc1..xxxx   # set to enable the OCI control-plane sections

# --- Autonomous DB health monitoring (T1, read-only) -------------------------
# In-DB resource/health (sessions, CPU, storage, blockers) via dba_ai_conn + the
# ADB lifecycle/auto-scaling state via the OCI CLI. Read-only; no --execute.
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/check_adb_health.sh --adb-ocid $ODB_ADB_OCID >> /var/log/oracle-dba/cloud-oci/cron_adb_health.out 2>&1

# --- Autonomous patch / maintenance status (T1, read-only) -------------------
# ADB is AUTO-PATCHED by Oracle; this only OBSERVES the applied RU inventory, the
# registry validity, invalid objects, and the OCI maintenance window. Read-only.
0 7 * * *  oracle  $ODB_HOME/scripts/checks/check_patch_status.sh --adb-ocid $ODB_ADB_OCID >> /var/log/oracle-dba/cloud-oci/cron_patch_status.out 2>&1

# --- Cloud backup-retention drift-correct (T2, reversible) -------------------
# Re-asserts the desired automatic-backup retention (idempotent: no-ops when the
# retention already matches). Safe to repeat. Drop --execute for preview-only.
# Enable only when ODB_ADB_OCID is set; for Base DB use --target base-db + --database-ocid.
30 6 * * 0  oracle  $ODB_HOME/scripts/configure_cloud_backup.sh --target adb --adb-ocid $ODB_ADB_OCID --retention-days 30 --execute >> /var/log/oracle-dba/cloud-oci/cron_backup_cfg.out 2>&1

# --- Auto-scaling drift-correct (T2, reversible) -----------------------------
# Re-asserts the desired compute auto-scaling state (idempotent: no-ops when the
# flag already matches). Online + reversible. Drop --execute for preview-only.
45 6 * * 0  oracle  $ODB_HOME/scripts/configure_autoscaling.sh --adb-ocid $ODB_ADB_OCID --compute true --execute >> /var/log/oracle-dba/cloud-oci/cron_autoscale.out 2>&1

# =============================================================================
# NOT scheduled (one-shot T2 or TIER 3, human-driven): ADB/Base DB provisioning
# (provision_autonomous_db / provision_base_db - run on demand, not periodically),
# IAM policy create/update (driven by a policy-as-code change, not a timer),
# and ALL of references/runbooks.md (ExaCC management, cloud migration ZDM/DMS,
# IAM policy removal, resource termination) - those require an approval token.
# =============================================================================
