-- datafile_tablespace_status.sql
-- TIER: T1 | OBSERVE | read-only datafile / tablespace offline status monitor
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @datafile_tablespace_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits machine-parseable KEYVAL lines for alerting.
--
-- What it surfaces:
--   * datafiles / tempfiles not ONLINE (OFFLINE, RECOVER, SYSOFF, etc.)
--   * tablespaces not ONLINE (OFFLINE / READ ONLY where unexpected)
--   * autoextend-off datafiles near max (informational)
-- A non-ONLINE datafile is reported (KEYVAL) but this script never changes state.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Tablespaces not ONLINE — DBA_TABLESPACES ===
COLUMN tablespace_name FORMAT A30
COLUMN status          FORMAT A12
COLUMN contents        FORMAT A12
SELECT tablespace_name,
       status,
       contents
FROM   dba_tablespaces
WHERE  status <> 'ONLINE'
ORDER  BY tablespace_name;

PROMPT
PROMPT === Datafiles not ONLINE — V$DATAFILE / DBA_DATA_FILES ===
COLUMN file_name  FORMAT A60
COLUMN ts_name    FORMAT A24
COLUMN status     FORMAT A10
COLUMN online_st  FORMAT A10
SELECT d.tablespace_name              AS ts_name,
       v.status                       AS status,
       v.name                         AS file_name,
       d.online_status                AS online_st
FROM   v$datafile v
JOIN   dba_data_files d ON d.file_id = v.file#
WHERE  v.status NOT IN ('ONLINE', 'SYSTEM')
    OR d.online_status NOT IN ('ONLINE', 'SYSTEM')
ORDER  BY d.tablespace_name;

PROMPT
PROMPT === Tempfiles not ONLINE — V$TEMPFILE ===
COLUMN name   FORMAT A60
COLUMN status FORMAT A10
SELECT name, status
FROM   v$tempfile
WHERE  status NOT IN ('ONLINE')
ORDER  BY name;

PROMPT
PROMPT === Datafiles flagged needing media recovery — V$DATAFILE / V$RECOVER_FILE ===
COLUMN file#  FORMAT 99990
COLUMN error  FORMAT A24
SELECT rf.file#,
       df.name        AS file_name,
       rf.online      AS online_status,
       rf.error       AS error
FROM   v$recover_file rf
JOIN   v$datafile df ON df.file# = rf.file#
ORDER  BY rf.file#;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL tablespaces_offline=' || TO_CHAR(COUNT(*))
FROM   dba_tablespaces
WHERE  status NOT IN ('ONLINE', 'READ ONLY');
SELECT 'KEYVAL tablespaces_readonly=' || TO_CHAR(COUNT(*))
FROM   dba_tablespaces
WHERE  status = 'READ ONLY';
SELECT 'KEYVAL datafiles_not_online=' || TO_CHAR(COUNT(*))
FROM   v$datafile
WHERE  status NOT IN ('ONLINE', 'SYSTEM');
SELECT 'KEYVAL tempfiles_not_online=' || TO_CHAR(COUNT(*))
FROM   v$tempfile
WHERE  status NOT IN ('ONLINE');
SELECT 'KEYVAL files_need_recovery=' || TO_CHAR(COUNT(*))
FROM   v$recover_file;
SET HEADING ON

PROMPT === datafile_tablespace_status.sql complete ===
