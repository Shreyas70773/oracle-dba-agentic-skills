-- dg_config_check.sql
-- TIER: T1 | OBSERVE | read-only Data Guard configuration readiness report
-- Run via SQLcl saved connection dba_ai_conn:  @dg_config_check.sql
-- Runs on Oracle 19c and 23ai, EE. No DML/DDL. No secrets.
--
-- Use this as the read-only PRE-FLIGHT inventory before any T3 Data Guard runbook
-- (setup, standby build/rebuild, FSFO, switchover/failover, cascaded standby). It
-- reports the prerequisites the runbooks require and emits PASS/FAIL KEYVAL lines.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 120
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Core readiness flags — V$DATABASE ===
COLUMN db_unique_name  FORMAT A20
COLUMN log_mode        FORMAT A14
COLUMN force_logging   FORMAT A14
COLUMN flashback_on    FORMAT A14
COLUMN remote_archive  FORMAT A14
COLUMN dataguard_broker FORMAT A10
SELECT db_unique_name,
       log_mode,
       force_logging,
       flashback_on,
       remote_archive,
       dataguard_broker,
       protection_mode,
       database_role
FROM   v$database;

PROMPT
PROMPT === Key Data Guard parameters — V$PARAMETER ===
COLUMN name  FORMAT A28
COLUMN value FORMAT A80
SELECT name, value
FROM   v$parameter
WHERE  name IN ('db_name','db_unique_name','log_archive_config',
                'log_archive_dest_1','log_archive_dest_2','log_archive_dest_state_2',
                'fal_server','fal_client','standby_file_management',
                'db_file_name_convert','log_file_name_convert',
                'dg_broker_start','dg_broker_config_file1','dg_broker_config_file2',
                'remote_login_passwordfile','db_recovery_file_dest')
ORDER  BY name;

PROMPT
PROMPT === Online redo log groups + sizes (SRLs must match these) — V$LOG ===
COLUMN bytes_mb FORMAT 999990
SELECT thread#, group#, bytes/1024/1024 AS bytes_mb, members, status
FROM   v$log ORDER BY thread#, group#;

PROMPT
PROMPT === Standby redo logs present — V$STANDBY_LOG ===
SELECT thread#, group#, bytes/1024/1024 AS bytes_mb, status FROM v$standby_log ORDER BY thread#, group#;

PROMPT
PROMPT === TDE wallet status (if encrypted; needed for standby build) — V$ENCRYPTION_WALLET ===
COLUMN wrl_type FORMAT A10
COLUMN status   FORMAT A16
COLUMN wallet_type FORMAT A16
SELECT wrl_type, status, wallet_type FROM v$encryption_wallet;

PROMPT
PROMPT === Readiness PASS/FAIL summary (KEYVAL, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL archivelog=' || CASE WHEN log_mode='ARCHIVELOG' THEN 'PASS' ELSE 'FAIL' END FROM v$database;
SELECT 'KEYVAL force_logging=' || CASE WHEN force_logging='YES' THEN 'PASS' ELSE 'FAIL' END FROM v$database;
SELECT 'KEYVAL flashback_on=' || CASE WHEN flashback_on LIKE 'YES%' THEN 'PASS' ELSE 'WARN' END FROM v$database;
SELECT 'KEYVAL standby_file_management=' ||
       CASE WHEN UPPER(value)='AUTO' THEN 'PASS' ELSE 'WARN' END
FROM   v$parameter WHERE name='standby_file_management';
SELECT 'KEYVAL standby_redo_logs=' ||
       CASE WHEN (SELECT COUNT(*) FROM v$standby_log) > 0 THEN 'PASS' ELSE 'FAIL' END FROM dual;
SELECT 'KEYVAL log_archive_config_set=' ||
       CASE WHEN value IS NOT NULL AND value <> '' THEN 'PASS' ELSE 'WARN' END
FROM   v$parameter WHERE name='log_archive_config';
SELECT 'KEYVAL broker_started=' ||
       CASE WHEN UPPER(value)='TRUE' THEN 'YES' ELSE 'NO' END
FROM   v$parameter WHERE name='dg_broker_start';
SELECT 'KEYVAL db_unique_name=' || db_unique_name FROM v$database;
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SET HEADING ON

PROMPT === dg_config_check.sql complete ===
