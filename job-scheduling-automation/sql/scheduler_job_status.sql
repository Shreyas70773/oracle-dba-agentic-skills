-- scheduler_job_status.sql
-- TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER job + run status report
-- Run via SQLcl saved connection dba_ai_conn:  @scheduler_job_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits greppable KEYVAL lines for downstream alerting.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Scheduler jobs inventory (DBA_SCHEDULER_JOBS) ===
COLUMN owner          FORMAT A20
COLUMN job_name       FORMAT A34
COLUMN enabled        FORMAT A8
COLUMN state          FORMAT A14
COLUMN job_class      FORMAT A22
COLUMN failure_count  FORMAT 99990
COLUMN run_count      FORMAT 999990
COLUMN next_run       FORMAT A20
SELECT owner                                                    AS owner,
       job_name                                                 AS job_name,
       enabled                                                  AS enabled,
       state                                                    AS state,
       job_class                                                AS job_class,
       failure_count                                            AS failure_count,
       run_count                                                AS run_count,
       TO_CHAR(next_run_date, 'YYYY-MM-DD HH24:MI')             AS next_run
FROM   dba_scheduler_jobs
ORDER  BY DECODE(state, 'BROKEN', 0, 'FAILED', 1, 'DISABLED', 2, 9),
          failure_count DESC, owner, job_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Currently RUNNING jobs (DBA_SCHEDULER_RUNNING_JOBS) ===
COLUMN owner       FORMAT A20
COLUMN job_name    FORMAT A34
COLUMN session_id  FORMAT A14
COLUMN elapsed     FORMAT A18
COLUMN cpu_used    FORMAT A18
SELECT owner                                                    AS owner,
       job_name                                                 AS job_name,
       session_id                                               AS session_id,
       TO_CHAR(elapsed_time)                                    AS elapsed,
       TO_CHAR(cpu_used)                                        AS cpu_used
FROM   dba_scheduler_running_jobs
ORDER  BY owner, job_name;

PROMPT
PROMPT === Job runs in last 7 days, FAILED / ERROR / STOPPED first (DBA_SCHEDULER_JOB_RUN_DETAILS) ===
COLUMN owner       FORMAT A18
COLUMN job_name    FORMAT A30
COLUMN status      FORMAT A14
COLUMN error#      FORMAT 9999990
COLUMN actual      FORMAT A20
COLUMN run_dur     FORMAT A16
SELECT owner                                                    AS owner,
       job_name                                                 AS job_name,
       status                                                   AS status,
       error#                                                   AS "ERROR#",
       TO_CHAR(actual_start_date, 'YYYY-MM-DD HH24:MI')         AS actual,
       TO_CHAR(run_duration)                                    AS run_dur
FROM   dba_scheduler_job_run_details
WHERE  log_date > SYSTIMESTAMP - INTERVAL '7' DAY
ORDER  BY DECODE(status, 'SUCCEEDED', 9, 0), actual_start_date DESC
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Disabled program/job-class/window-group dependencies (DBA_SCHEDULER_PROGRAMS) ===
COLUMN owner        FORMAT A20
COLUMN program_name FORMAT A34
COLUMN program_type FORMAT A18
COLUMN enabled      FORMAT A8
SELECT owner                                                    AS owner,
       program_name                                             AS program_name,
       program_type                                             AS program_type,
       enabled                                                  AS enabled
FROM   dba_scheduler_programs
WHERE  enabled = 'FALSE'
ORDER  BY owner, program_name
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Summary KEYVAL lines (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL broken_jobs=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_jobs WHERE state = 'BROKEN';
SELECT 'KEYVAL disabled_jobs=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_jobs WHERE enabled = 'FALSE';
SELECT 'KEYVAL running_jobs=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_running_jobs;
SELECT 'KEYVAL failed_runs_24h=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_job_run_details
WHERE  log_date > SYSTIMESTAMP - INTERVAL '1' DAY
  AND  status IN ('FAILED', 'ERROR', 'STOPPED');
SELECT 'KEYVAL jobs_with_failures=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_jobs WHERE failure_count > 0;
SET HEADING ON

PROMPT === scheduler_job_status.sql complete ===
