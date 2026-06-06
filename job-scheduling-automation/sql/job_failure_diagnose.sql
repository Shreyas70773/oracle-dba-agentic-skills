-- job_failure_diagnose.sql
-- TIER: T1 | OBSERVE | read-only deep-dive into a failing DBMS_SCHEDULER job
-- Run via SQLcl saved connection dba_ai_conn, scoped to one job:
--   DEFINE JOB_OWNER=HR
--   DEFINE JOB_NAME=LOAD_FACTS
--   @job_failure_diagnose.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Surfaces the error stack / additional_info to drive triage.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 300
SET LONG 32000
SET LONGCHUNKSIZE 32000
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- The wrapper DEFINEs JOB_OWNER / JOB_NAME before @-calling this script. If run
-- ad-hoc the &-substitution will prompt for any undefined value (SET DEFINE ON).
SET DEFINE ON
DEFINE JOB_OWNER = "&JOB_OWNER"
DEFINE JOB_NAME  = "&JOB_NAME"

PROMPT === Target job definition (DBA_SCHEDULER_JOBS) — &JOB_OWNER..&JOB_NAME ===
COLUMN attribute FORMAT A28
COLUMN value     FORMAT A120
SELECT 'enabled'        AS attribute, enabled                              AS value FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'state',           state            FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'job_class',       job_class        FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'program_name',    NVL(program_name,'(inline)') FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'job_action',      SUBSTR(job_action,1,110) FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'schedule',        SUBSTR(NVL(repeat_interval, schedule_name),1,110) FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'failure_count',   TO_CHAR(failure_count) FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'max_failures',    TO_CHAR(max_failures)  FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'last_start_date', TO_CHAR(last_start_date,'YYYY-MM-DD HH24:MI:SS') FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'next_run_date',   TO_CHAR(next_run_date,'YYYY-MM-DD HH24:MI:SS')   FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME')
UNION ALL SELECT 'restartable',     restartable      FROM dba_scheduler_jobs WHERE owner=UPPER('&JOB_OWNER') AND job_name=UPPER('&JOB_NAME');

PROMPT
PROMPT === Last 25 run details with error stack (DBA_SCHEDULER_JOB_RUN_DETAILS) ===
COLUMN log_date    FORMAT A22
COLUMN status      FORMAT A12
COLUMN error#      FORMAT 9999990
COLUMN run_dur     FORMAT A14
COLUMN additional_info FORMAT A120
SELECT TO_CHAR(log_date, 'YYYY-MM-DD HH24:MI:SS')               AS log_date,
       status                                                   AS status,
       error#                                                   AS "ERROR#",
       TO_CHAR(run_duration)                                    AS run_dur,
       SUBSTR(additional_info, 1, 4000)                         AS additional_info
FROM   dba_scheduler_job_run_details
WHERE  owner = UPPER('&JOB_OWNER')
  AND  job_name = UPPER('&JOB_NAME')
ORDER  BY log_date DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Job log entries (DBA_SCHEDULER_JOB_LOG, includes RETRY/STOP/recovery operations) ===
COLUMN log_date  FORMAT A22
COLUMN operation FORMAT A14
COLUMN status    FORMAT A14
SELECT TO_CHAR(log_date, 'YYYY-MM-DD HH24:MI:SS')               AS log_date,
       operation                                                AS operation,
       status                                                   AS status
FROM   dba_scheduler_job_log
WHERE  owner = UPPER('&JOB_OWNER')
  AND  job_name = UPPER('&JOB_NAME')
ORDER  BY log_date DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Summary KEYVAL lines (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL job_state=' || NVL(MAX(state),'NOT_FOUND')
FROM   dba_scheduler_jobs
WHERE  owner = UPPER('&JOB_OWNER') AND job_name = UPPER('&JOB_NAME');
SELECT 'KEYVAL failure_count=' || NVL(TO_CHAR(MAX(failure_count)),'0')
FROM   dba_scheduler_jobs
WHERE  owner = UPPER('&JOB_OWNER') AND job_name = UPPER('&JOB_NAME');
SELECT 'KEYVAL last_error=' || NVL(TO_CHAR(MAX(error#)),'0')
FROM   dba_scheduler_job_run_details
WHERE  owner = UPPER('&JOB_OWNER') AND job_name = UPPER('&JOB_NAME')
  AND  log_date > SYSTIMESTAMP - INTERVAL '7' DAY;
SET HEADING ON

PROMPT === job_failure_diagnose.sql complete ===
