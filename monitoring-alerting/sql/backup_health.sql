-- backup_health.sql
-- TIER: T1 | OBSERVE | read-only backup success/failure monitor (monitoring domain)
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @backup_health.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No RMAN mutation.
--
-- Scope note: the backup-and-recovery skill owns deep RMAN job analysis. THIS query
-- is the lightweight monitoring/alerting roll-up: did the most recent backups succeed,
-- how stale are they, are any jobs failing — for threshold-driven alerting/ticketing.
--
-- &&MAX_DB_AGE_HOURS / &&MAX_ARCH_AGE_HOURS substituted by wrapper (defaults 26 / 4).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 120
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE MAX_DB_AGE_HOURS   = 26
DEFINE MAX_ARCH_AGE_HOURS = 4

PROMPT === Last 10 RMAN backup jobs — V$RMAN_BACKUP_JOB_DETAILS ===
COLUMN input_type FORMAT A18
COLUMN status     FORMAT A24
COLUMN start_time FORMAT A18
COLUMN end_time   FORMAT A18
SELECT input_type,
       status,
       TO_CHAR(start_time, 'YYYY-MM-DD HH24:MI') AS start_time,
       TO_CHAR(end_time,   'YYYY-MM-DD HH24:MI') AS end_time
FROM   v$rman_backup_job_details
ORDER  BY start_time DESC
FETCH FIRST 10 ROWS ONLY;

PROMPT
PROMPT === Backup age + failure roll-up (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL last_db_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time)) * 24, 1)), 'NULL')
FROM   v$backup_datafile;
SELECT 'KEYVAL last_arch_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time)) * 24, 1)), 'NULL')
FROM   v$backup_redolog;
SELECT 'KEYVAL backup_jobs_failed_24h=' || TO_CHAR(COUNT(*))
FROM   v$rman_backup_job_details
WHERE  start_time > SYSDATE - 1
  AND  status NOT IN ('COMPLETED');
SELECT 'KEYVAL backup_jobs_failed_7d=' || TO_CHAR(COUNT(*))
FROM   v$rman_backup_job_details
WHERE  start_time > SYSDATE - 7
  AND  status NOT IN ('COMPLETED');
-- Threshold breach flags (1 = breached) using the wrapper-supplied limits.
SELECT 'KEYVAL db_backup_stale=' ||
       CASE WHEN NVL((SELECT ROUND((SYSDATE - MAX(completion_time)) * 24, 1) FROM v$backup_datafile), 99999)
                 > &&MAX_DB_AGE_HOURS THEN '1' ELSE '0' END
FROM dual;
SELECT 'KEYVAL arch_backup_stale=' ||
       CASE WHEN NVL((SELECT ROUND((SYSDATE - MAX(completion_time)) * 24, 1) FROM v$backup_redolog), 99999)
                 > &&MAX_ARCH_AGE_HOURS THEN '1' ELSE '0' END
FROM dual;
SET HEADING ON

PROMPT === backup_health.sql complete ===
