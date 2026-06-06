# =============================================================================
# Oracle DBA - Networking & Connectivity : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) jobs only. The mutating networking actions
# (listener restart/reload, listener.ora / tnsnames.ora edits, ALTER SYSTEM
# REGISTER) are EVENT-DRIVEN (run on demand after a config change or incident),
# NOT on a timer - so they are intentionally NOT scheduled here. The Tier-3
# work (CMAN setup, SDU/buffer tuning) lives in references/runbooks.md and is
# human-driven only (require_approval_token). Never schedule a T3 action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-networking (system crontab: includes the
#     user field shown) or paste the lines (minus the user field) into
#     `crontab -e` for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope, and whose ORACLE_HOME/bin (lsnrctl,
#     tnsping) is on PATH. Secrets come from the wallet only - never in this file.
#   - These are read-only monitors; they emit metrics/findings to the log for
#     downstream alerting and never change configuration.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/networking-connectivity
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin
ODB_LISTENER=LISTENER

# --- Listener status monitor (T1, read-only) every 5 min --------------------
# Surfaces a down/hung listener fast (ORA-12541 first responder). On Grid/Restart
# hosts set ODB_USE_SRVCTL=1 so the probe uses srvctl.
*/5 * * * *  oracle  $ODB_HOME/scripts/listener_restart.sh status --listener $ODB_LISTENER >> /var/log/oracle-dba/networking/cron_listener_status.out 2>&1

# --- tnsping connectivity probe (T1, read-only) every 5 min -----------------
# End-to-end alias resolution + listener reachability for the primary service
# alias. Add --tcp to also isolate firewall/route issues; --connect for a full
# wallet-backed DB smoke test. Replace ORCLPDB1 with your service alias.
*/5 * * * *  oracle  $ODB_HOME/scripts/tnsping_test.sh --alias ORCLPDB1 >> /var/log/oracle-dba/networking/cron_tnsping.out 2>&1

# --- Service registration status (T1, read-only) every 15 min ---------------
# Confirms the instance is publishing its service_names and how (dynamic READY vs
# static UNKNOWN). Pairs with `lsnrctl status` to catch ORA-12514 (lost dynamic
# registration) before clients do.
*/15 * * * *  oracle  $ODB_HOME/scripts/service_registration.sh status >> /var/log/oracle-dba/networking/cron_svc_reg_status.out 2>&1

# --- Layered ORA-12xxx connection diagnosis (T1, read-only) hourly ----------
# Full-stack triage (tnsping -> lsnrctl -> [TCP] -> in-DB facts). Cheap, read-only,
# and logs finding=... lines you can alert on. Add --tcp for firewall isolation.
0 * * * *  oracle  $ODB_HOME/scripts/connection_diagnose.sh --alias ORCLPDB1 --listener $ODB_LISTENER >> /var/log/oracle-dba/networking/cron_conn_diag.out 2>&1

# =============================================================================
# NOT scheduled (run on demand, after a config change or incident):
#   listener_restart.sh reload|start|stop|restart   (T2)
#   listener_create_config.sh                        (T2)
#   tnsnames_maintenance.sh add|update|remove        (T2)
#   service_registration.sh force                    (T2)
# NOT scheduled (TIER 3, human-driven only): CMAN setup, network/SDU/buffer
# tuning - see references/runbooks.md (require_approval_token).
# =============================================================================
