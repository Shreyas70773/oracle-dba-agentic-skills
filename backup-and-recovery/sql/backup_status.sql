-- backup_status.sql
-- TIER: T1 | OBSERVE | read-only RMAN backup job + status report
-- Run via SQLcl saved connection dba_ai_conn:  @backup_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Output is greppable key=value friendly where practical.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === RMAN backup jobs (last 7 days) — V$RMAN_BACKUP_JOB_DETAILS ===
COLUMN input_type        FORMAT A18
COLUMN status            FORMAT A24
COLUMN start_time        FORMAT A20
COLUMN end_time          FORMAT A20
COLUMN in_gb             FORMAT 999990.99
COLUMN out_gb            FORMAT 999990.99
COLUMN elapsed           FORMAT A14
SELECT session_recid                                            AS session_recid,
       input_type                                               AS input_type,
       status                                                   AS status,
       TO_CHAR(start_time, 'YYYY-MM-DD HH24:MI')                AS start_time,
       TO_CHAR(end_time,   'YYYY-MM-DD HH24:MI')                AS end_time,
       ROUND(input_bytes  / 1073741824, 2)                      AS in_gb,
       ROUND(output_bytes / 1073741824, 2)                      AS out_gb,
       time_taken_display                                       AS elapsed
FROM   v$rman_backup_job_details
WHERE  start_time > SYSDATE - 7
ORDER  BY start_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === RMAN operation status (last 7 days, non-COMPLETED first) — V$RMAN_STATUS ===
COLUMN operation        FORMAT A22
COLUMN status           FORMAT A24
COLUMN object_type      FORMAT A16
COLUMN mbytes_processed FORMAT 99999990
SELECT recid                                                    AS recid,
       operation                                                AS operation,
       status                                                   AS status,
       object_type                                              AS object_type,
       mbytes_processed                                         AS mbytes_processed,
       TO_CHAR(start_time, 'YYYY-MM-DD HH24:MI')                AS start_time,
       TO_CHAR(end_time,   'YYYY-MM-DD HH24:MI')                AS end_time
FROM   v$rman_status
WHERE  start_time > SYSDATE - 7
ORDER  BY DECODE(status, 'COMPLETED', 1, 0), start_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Failed / errored RMAN sessions (last 7 days) — V$RMAN_BACKUP_JOB_DETAILS ===
SELECT session_recid                                            AS session_recid,
       input_type                                               AS input_type,
       status                                                   AS status,
       TO_CHAR(start_time, 'YYYY-MM-DD HH24:MI')                AS start_time
FROM   v$rman_backup_job_details
WHERE  start_time > SYSDATE - 7
  AND  status NOT IN ('COMPLETED')
ORDER  BY start_time DESC;

PROMPT
PROMPT === Most recent datafile/archivelog backup age — V$BACKUP_DATAFILE / V$BACKUP_REDOLOG ===
COLUMN backup_class FORMAT A16
COLUMN newest       FORMAT A20
COLUMN age_hours    FORMAT 999990.9
SELECT 'datafile'                                               AS backup_class,
       TO_CHAR(MAX(completion_time), 'YYYY-MM-DD HH24:MI')      AS newest,
       ROUND((SYSDATE - MAX(completion_time)) * 24, 1)          AS age_hours
FROM   v$backup_datafile
UNION ALL
SELECT 'archivelog'                                             AS backup_class,
       TO_CHAR(MAX(completion_time), 'YYYY-MM-DD HH24:MI')      AS newest,
       ROUND((SYSDATE - MAX(completion_time)) * 24, 1)          AS age_hours
FROM   v$backup_redolog;

PROMPT
PROMPT === Flash Recovery Area usage — V$RECOVERY_AREA_USAGE / V$RECOVERY_FILE_DEST ===
COLUMN file_type            FORMAT A24
COLUMN pct_space_used       FORMAT 9990.99
COLUMN pct_space_reclaimable FORMAT 9990.99
SELECT file_type                                                AS file_type,
       percent_space_used                                       AS pct_space_used,
       percent_space_reclaimable                                AS pct_space_reclaimable,
       number_of_files                                          AS number_of_files
FROM   v$recovery_area_usage
ORDER  BY percent_space_used DESC;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL last_db_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time)) * 24, 1)), 'NULL')
FROM   v$backup_datafile;
SELECT 'KEYVAL last_arch_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time)) * 24, 1)), 'NULL')
FROM   v$backup_redolog;
SELECT 'KEYVAL failed_jobs_7d=' || TO_CHAR(COUNT(*))
FROM   v$rman_backup_job_details
WHERE  start_time > SYSDATE - 7
  AND  status NOT IN ('COMPLETED');
SELECT 'KEYVAL fra_pct_used=' ||
       NVL(TO_CHAR(ROUND(SUM(percent_space_used), 2)), '0')
FROM   v$recovery_area_usage;
SET HEADING ON

PROMPT === backup_status.sql complete ===
