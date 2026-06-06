-- dg_status.sql
-- TIER: T1 | OBSERVE | read-only Data Guard role / mode / apply-lag report
-- Run via SQLcl saved connection dba_ai_conn:  @dg_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Run on EITHER primary or standby — output adapts.
-- Emits machine-parseable KEYVAL lines for the wrapper scripts to grep.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Database identity, role and protection mode — V$DATABASE ===
COLUMN db_unique_name     FORMAT A20
COLUMN database_role      FORMAT A18
COLUMN open_mode          FORMAT A20
COLUMN protection_mode    FORMAT A22
COLUMN protection_level   FORMAT A22
COLUMN switchover_status  FORMAT A22
SELECT db_unique_name,
       database_role,
       open_mode,
       protection_mode,
       protection_level,
       switchover_status,
       dataguard_broker,
       force_logging,
       flashback_on
FROM   v$database;

PROMPT
PROMPT === Standby apply / transport lag — V$DATAGUARD_STATS (run on standby) ===
COLUMN name      FORMAT A24
COLUMN value     FORMAT A28
COLUMN unit      FORMAT A28
COLUMN time_computed FORMAT A22
SELECT name, value, unit, time_computed, datum_time
FROM   v$dataguard_stats
WHERE  name IN ('apply lag','transport lag','apply finish time','estimated startup time')
ORDER  BY name;

PROMPT
PROMPT === Managed Recovery (MRP) and Redo Apply processes — V$MANAGED_STANDBY ===
COLUMN process   FORMAT A10
COLUMN status    FORMAT A14
COLUMN client_process FORMAT A14
COLUMN thread#   FORMAT 9999
COLUMN sequence# FORMAT 99999999
SELECT process, status, client_process, thread#, sequence#, block#, blocks
FROM   v$managed_standby
WHERE  process IN ('MRP0','RFS','LNS','ARCH')
ORDER  BY process, thread#;

PROMPT
PROMPT === Redo transport / archive destinations — V$ARCHIVE_DEST_STATUS ===
COLUMN dest_name   FORMAT A22
COLUMN status      FORMAT A12
COLUMN type        FORMAT A10
COLUMN recovery_mode FORMAT A22
COLUMN destination FORMAT A30
COLUMN error       FORMAT A30
SELECT dest_id,
       dest_name,
       status,
       type,
       recovery_mode,
       destination,
       gap_status,
       error
FROM   v$archive_dest_status
WHERE  status <> 'INACTIVE'
ORDER  BY dest_id;

PROMPT
PROMPT === Detected archive gaps — V$ARCHIVE_GAP (empty = no gap) ===
SELECT thread#, low_sequence#, high_sequence#
FROM   v$archive_gap
ORDER  BY thread#;

PROMPT
PROMPT === Standby redo logs (SRLs) present — V$STANDBY_LOG ===
COLUMN status FORMAT A12
SELECT group#, thread#, sequence#, bytes/1024/1024 AS mb, used, status
FROM   v$standby_log
ORDER  BY thread#, group#;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_unique_name='   || db_unique_name   FROM v$database;
SELECT 'KEYVAL database_role='    || database_role    FROM v$database;
SELECT 'KEYVAL open_mode='        || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL protection_mode='  || REPLACE(protection_mode,' ','_')  FROM v$database;
SELECT 'KEYVAL protection_level=' || REPLACE(protection_level,' ','_') FROM v$database;
SELECT 'KEYVAL broker='           || dataguard_broker  FROM v$database;
SELECT 'KEYVAL switchover_status='|| REPLACE(switchover_status,' ','_') FROM v$database;
SELECT 'KEYVAL apply_lag_sec=' ||
       NVL(TO_CHAR(EXTRACT(DAY    FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 86400 +
                   EXTRACT(HOUR   FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 3600 +
                   EXTRACT(MINUTE FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||'')) * 60 +
                   EXTRACT(SECOND FROM TO_DSINTERVAL('+'||REPLACE(value,' ','')||''))), 'NA')
FROM   v$dataguard_stats WHERE name = 'apply lag' AND value IS NOT NULL;
SELECT 'KEYVAL mrp_running=' ||
       CASE WHEN EXISTS (SELECT 1 FROM v$managed_standby WHERE process='MRP0') THEN 'YES' ELSE 'NO' END
FROM   dual;
SELECT 'KEYVAL archive_gaps=' || TO_CHAR(COUNT(*)) FROM v$archive_gap;
SET HEADING ON

PROMPT === dg_status.sql complete ===
