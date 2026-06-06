# =============================================================================
# Oracle DBA - RAC / High Availability : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a structural / recovery / fencing action - OCR/voting
# restore, node add/remove, SCAN identity change, eviction remediation, GI
# rolling restart, and the full Application Continuity rollout are TIER 3, live
# in references/runbooks.md, and are human-driven (require_approval_token).
# Never schedule a T3 action.
#
# WHAT IS schedulable here:
#   * read-only health snapshots / forensics feeds (T1) - safe to run on a timer
#   * OCR manual backup (T2) - write-only, never alters the live OCR
# WHAT IS NOT scheduled (situational / operator-driven, even though some are T2):
#   * instance start/stop, service add/start/stop/modify/relocate/remove,
#     VIP/SCAN stop/start, SCAN port change - these are deliberate maintenance
#     actions, not periodic jobs; run them by hand with --execute.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-rac (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`.
#   - The OCR manualbackup line MUST run as root (ocrconfig -manualbackup is
#     root-only); the read-only snapshots run as the Grid Infrastructure owner.
#   - SQLcl reports use the wallet-backed saved connection dba_ai_conn; host GI
#     tools use OS / Grid-owner authentication. Secrets come from the wallet only
#     - never put credentials in this file.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     a line into a safe preview-only run.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/rac-high-availability
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily host Clusterware status snapshot (T1, read-only) ------------------
# Captures crsctl/srvctl/olsnodes/ocrcheck status each morning so resource,
# SCAN, ASM and votedisk drift surfaces before business hours. Read-only; no
# --execute. Run as the GI owner (set --grid-home if ORACLE_HOME is not set).
30 6 * * *  grid  $ODB_HOME/scripts/clusterware_diag.sh >> /var/log/oracle-dba/rac/cron_clusterware_diag.out 2>&1

# --- Weekly OCR manual backup (T2, write-only, ROOT) -------------------------
# Takes a manual OCR backup before the weekly change window as an extra safety
# copy alongside the automatic OCR backups. Idempotent: no-ops if a manual
# backup younger than --window-hours (default 24) already exists. Write-only -
# it NEVER alters the live OCR. MUST run as root. Restoring OCR is TIER 3
# (references/runbooks.md#ocr-voting) and is never scheduled.
0 1 * * 0  root  $ODB_HOME/scripts/ocr_backup.sh manualbackup --execute >> /var/log/oracle-dba/rac/cron_ocr_backup.out 2>&1

# --- OPTIONAL: in-DB interconnect / Cache Fusion health feed (T1, read-only) --
# Periodic GCS/GES + "gc" latency snapshot through the SQLcl saved connection
# dba_ai_conn for trend baselining. Read-only. connect_db is provided by
# _common/scripts/lib.sh; run as the account whose wallet maps dba_ai_conn.
# 0 */4 * * *  oracle  . $ODB_HOME/../_common/scripts/lib.sh; connect_db rac interconnect-health "@$ODB_HOME/sql/interconnect_health.sql" >> /var/log/oracle-dba/rac/cron_interconnect_health.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): OCR/voting-disk restore/replace,
# node add/remove, new node VIP / SCAN name or VIP-set change, eviction/
# split-brain remediation, interconnect (private NIC/HAIP) change, GI rolling
# restart/patch, full Application Continuity architecture rollout. See
# references/runbooks.md (require_approval_token).
# Also NOT scheduled (situational T2, run by hand with --execute): instance
# start/stop, service add/start/stop/modify/relocate/remove, VIP/SCAN stop/start,
# SCAN port change, AC/TAF and load-balancing attribute changes.
# =============================================================================
