-- dg_patch_readiness.sql
-- TIER: T1 | OBSERVE | read-only Data Guard readiness snapshot for standby-first patching
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @dg_patch_readiness.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition. Intended to be run on BOTH the
-- primary and the standby (the role columns tell you which you are on).
-- No DML/DDL. No secrets. Pure dictionary/V$ reads.
--
-- Purpose: BEFORE a standby-first / DG-based patch, confirm the configuration is healthy
-- and the standby is caught up (so it is safe to detach/patch the standby first, then
-- switch over). This is the SQL half; the dgmgrl SHOW/VALIDATE half is in the runbook
-- (host-only, cannot go through SQLcl MCP).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Role / open mode / protection ===
COLUMN database_role     FORMAT A18
COLUMN open_mode         FORMAT A16
COLUMN protection_mode   FORMAT A22
COLUMN protection_level  FORMAT A22
COLUMN switchover_status FORMAT A22
SELECT database_role, open_mode, protection_mode, protection_level, switchover_status
FROM   v$database;

PROMPT
PROMPT === Redo apply / MRP status (run on the STANDBY) ===
COLUMN process FORMAT A10
COLUMN status  FORMAT A14
COLUMN thread# FORMAT 9990
COLUMN sequence# FORMAT 999999990
COLUMN block#  FORMAT 999999990
SELECT process, status, thread#, sequence#, block#
FROM   v$managed_standby
WHERE  process IN ('MRP0','RFS','LGWR','ARCH')
ORDER  BY process, thread#;

PROMPT
PROMPT === Apply lag / transport lag (V$DATAGUARD_STATS) - want near zero before switchover ===
COLUMN name  FORMAT A26
COLUMN value FORMAT A30
COLUMN unit  FORMAT A20
SELECT name, value, unit, time_computed
FROM   v$dataguard_stats
WHERE  name IN ('apply lag','transport lag','apply finish time','estimated startup time');

PROMPT
PROMPT === Gap detection (V$ARCHIVE_GAP) - MUST be empty before relying on the standby ===
COLUMN thread# FORMAT 9990
COLUMN low_sequence#  FORMAT 999999990
COLUMN high_sequence# FORMAT 999999990
SELECT thread#, low_sequence#, high_sequence# FROM v$archive_gap;

PROMPT
PROMPT === Max sequence applied vs received (lag in log count) ===
SELECT thread#,
       MAX(CASE WHEN applied='YES' THEN sequence# END) AS max_applied,
       MAX(sequence#)                                  AS max_received
FROM   v$archived_log
WHERE  resetlogs_change# = (SELECT resetlogs_change# FROM v$database)
GROUP  BY thread#
ORDER  BY thread#;

PROMPT
PROMPT === Standby file management / data guard params relevant to patch/switchover ===
COLUMN name  FORMAT A30
COLUMN value FORMAT A50
SELECT name, value FROM v$parameter
WHERE  name IN ('log_archive_config','log_archive_dest_2','fal_server','fal_client',
                'standby_file_management','db_unique_name','dg_broker_start',
                'archive_lag_target','log_archive_max_processes')
ORDER  BY name;

PROMPT
PROMPT === Recovery / nologging-since-backup risk (unrecoverable changes break the standby) ===
COLUMN file# FORMAT 99990
COLUMN unrecoverable_change# FORMAT 999999999999
COLUMN unrecoverable_time    FORMAT A20
SELECT file#, unrecoverable_change#, unrecoverable_time
FROM   v$datafile
WHERE  unrecoverable_change# > 0
ORDER  BY file#
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Machine-parseable KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL protection_mode=' || REPLACE(protection_mode,' ','_') FROM v$database;
SELECT 'KEYVAL switchover_status=' || REPLACE(switchover_status,' ','_') FROM v$database;
SELECT 'KEYVAL archive_gaps=' || TO_CHAR(COUNT(*)) FROM v$archive_gap;
SELECT 'KEYVAL apply_lag_seconds=' ||
       NVL(TO_CHAR(EXTRACT(DAY FROM v.lag)*86400 + EXTRACT(HOUR FROM v.lag)*3600
            + EXTRACT(MINUTE FROM v.lag)*60 + EXTRACT(SECOND FROM v.lag)),'NULL')
FROM   (SELECT TO_DSINTERVAL('0 '||value) AS lag FROM v$dataguard_stats WHERE name='apply lag') v;
SELECT 'KEYVAL mrp_running=' ||
       CASE WHEN EXISTS (SELECT 1 FROM v$managed_standby WHERE process='MRP0') THEN 'YES' ELSE 'NO' END
FROM dual;
SET HEADING ON

PROMPT === dg_patch_readiness.sql complete ===
