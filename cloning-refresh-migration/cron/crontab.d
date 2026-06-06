# =============================================================================
# Oracle DBA - Cloning, Refresh & Migration : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here clones/duplicates/transports/cuts-over a database - every
# DESTRUCTIVE action (RMAN DUPLICATE, snapshot mount/OPEN RESETLOGS, TTS/XTTS
# transport + CONVERT, ZDM cutover, heterogeneous/GoldenGate cutover, DROP PDB)
# is TIER 3, lives in references/runbooks.md, and is human-driven
# (require_approval_token). Never schedule a destructive clone or a cutover.
#
# Only RECURRING jobs belong here. Snapshot clone, TTS/XTTS transport, RMAN
# DUPLICATE, ZDM eval, and heterogeneous readiness are EVENT-DRIVEN (run by hand
# at migration/clone time), so they are intentionally NOT scheduled.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-cloning (system crontab: includes the user
#     field shown) or paste the lines (minus the user field) into `crontab -e`
#     for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` (and the Data Pump wallet alias) is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only run.
#   - Refresh/mask jobs run ONLY against non-prod (--env-tag + --i-understand).
#     mask_apply.sql additionally enforces, in the database: an UNCONDITIONAL
#     %PROD%/%PRD% refusal (ENV_TAG can NOT override it), a required NONPROD marker
#     (DATABASE_PROPERTIES ODB_NONPROD_MARKER), and a CONFIRM_APPLY=APPLY commit gate.
#     The marker must be registered once per non-prod DB (see runbooks.md#mask) or the
#     masking step refuses. Never point these at production.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/cloning-refresh-migration
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Nightly refreshable-PDB refresh (T2) ------------------------------------
# Pull the latest source redo into a refreshable-clone PDB so non-prod tracks
# prod every morning. Idempotent: refreshing a current clone applies zero redo.
# Reversible: the clone can be dropped (T3 #pdb-clone). Adjust the target name.
0 2 * * 1-6  oracle  $ODB_HOME/scripts/pdb_clone_refresh.sh --op refresh --target SALES_TEST --execute >> /var/log/oracle-dba/cloning/cron_pdb_refresh.out 2>&1

# --- Weekly test/dev environment refresh + mask (T2) -------------------------
# One-shot non-prod refresh from a prod export, then de-identify PII for the
# weekend. --env-tag/--i-understand block accidental prod runs; children inherit
# dry-run/precheck/postcheck. Idempotent: re-running no-ops a COMPLETED import.
0 3 * * 0  oracle  $ODB_HOME/scripts/testdev_refresh.sh --strategy schema --directory DATA_PUMP_DIR --dumpfile sales_%U.dmp --schemas SALES --remap-schema SALES_PROD:SALES_TEST --env-tag TEST --i-understand --mask NONPROD_DEFAULT --execute >> /var/log/oracle-dba/cloning/cron_testdev_refresh.out 2>&1

# --- Daily migration source readiness snapshot (T1, read-only) ---------------
# Read-only readiness facts (version/charset/COMPATIBLE/TDE/redo-rate/invalid
# objects/supplemental logging) so a migration's source state is tracked daily
# before any clone/transport/ZDM planning. Runs the SQL via the SQLcl saved
# wallet connection dba_ai_conn. Pure observe; no --execute, changes nothing.
30 6 * * *  oracle  sql -S /@dba_ai_conn "@$ODB_HOME/sql/migration_source_readiness.sql" >> /var/log/oracle-dba/cloning/cron_migration_readiness.out 2>&1

# =============================================================================
# NOT scheduled (event-driven and/or TIER 3, human-driven only):
#   - RMAN DUPLICATE clone (T3 #clone-db); clone_db_precheck.sql is run on demand.
#   - Snapshot clone provision/mount: storage hook + T3 mount (#snapshot-clone).
#   - TTS / XTTS transport + RMAN CONVERT (T3 #tts / #xtts / #endian-convert).
#   - ZDM eval (run at migration time) and ZDM cutover (T3 #zdm-cutover).
#   - Heterogeneous readiness (run on demand) and GoldenGate cutover (T3 #heterogeneous).
#   - DROP clone PDB (T3 #pdb-clone) - the documented rollback, never scheduled.
# See references/runbooks.md.
# =============================================================================
