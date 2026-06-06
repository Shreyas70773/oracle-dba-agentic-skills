-- scheduler_job_failures.sql
-- TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER job-failure monitor
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @scheduler_job_failures.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Surfaces failed / broken scheduler jobs and chains. Does NOT enable,
-- disable, or re-run anything (that would be a T2 action and is out of scope).
--
-- Covers DBMS_SCHEDULER (DBA_SCHEDULER_*) which is the supported mechanism in 19c/23ai.
-- Legacy DBMS_JOB (DBA_JOBS) is included as a fallback for older app code.
--
-- &&LOOKBACK_HOURS substituted by wrapper (default 24).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE LOOKBACK_HOURS = 24

PROMPT === Disabled / broken scheduler jobs — DBA_SCHEDULER_JOBS ===
COLUMN owner      FORMAT A22
COLUMN job_name   FORMAT A36
COLUMN enabled    FORMAT A8
COLUMN state      FORMAT A14
COLUMN failures   FORMAT 999990
SELECT owner,
       job_name,
       enabled,
       state,
       failure_count AS failures
FROM   dba_scheduler_jobs
WHERE  enabled = 'FALSE'
    OR state IN ('BROKEN', 'STOPPED', 'STALLED')
    OR NVL(failure_count, 0) > 0
ORDER  BY NVL(failure_count, 0) DESC, owner, job_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Failed scheduler runs (last &&LOOKBACK_HOURS h) — DBA_SCHEDULER_JOB_RUN_DETAILS ===
COLUMN log_date    FORMAT A20
COLUMN job_name    FORMAT A36
COLUMN status      FORMAT A12
COLUMN error#      FORMAT 999990
COLUMN run_dur     FORMAT A16
SELECT TO_CHAR(log_date, 'YYYY-MM-DD HH24:MI') AS log_date,
       owner,
       job_name,
       status,
       error#,
       run_duration AS run_dur
FROM   dba_scheduler_job_run_details
WHERE  log_date > SYSTIMESTAMP - NUMTODSINTERVAL(&&LOOKBACK_HOURS, 'HOUR')
  AND  status <> 'SUCCEEDED'
ORDER  BY log_date DESC
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Auto-task / maintenance-window job failures (last &&LOOKBACK_HOURS h) — DBA_AUTOTASK_JOB_HISTORY ===
COLUMN window_name FORMAT A28
COLUMN client_name FORMAT A34
COLUMN job_status  FORMAT A12
SELECT TO_CHAR(window_start_time, 'YYYY-MM-DD HH24:MI') AS win_start,
       client_name,
       job_status
FROM   dba_autotask_job_history
WHERE  window_start_time > SYSTIMESTAMP - NUMTODSINTERVAL(&&LOOKBACK_HOURS, 'HOUR')
  AND  job_status <> 'SUCCEEDED'
ORDER  BY window_start_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Legacy DBMS_JOB broken jobs (fallback) — DBA_JOBS ===
COLUMN log_user FORMAT A20
COLUMN what     FORMAT A50
SELECT job, log_user, broken, failures,
       TO_CHAR(last_date, 'YYYY-MM-DD HH24:MI') AS last_run,
       SUBSTR(what, 1, 50) AS what
FROM   dba_jobs
WHERE  broken = 'Y' OR NVL(failures, 0) > 0
ORDER  BY NVL(failures, 0) DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL scheduler_jobs_broken=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_jobs
WHERE  state IN ('BROKEN', 'STALLED');
SELECT 'KEYVAL scheduler_jobs_disabled=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_jobs
WHERE  enabled = 'FALSE';
SELECT 'KEYVAL scheduler_runs_failed_window=' || TO_CHAR(COUNT(*))
FROM   dba_scheduler_job_run_details
WHERE  log_date > SYSTIMESTAMP - NUMTODSINTERVAL(&&LOOKBACK_HOURS, 'HOUR')
  AND  status <> 'SUCCEEDED';
SELECT 'KEYVAL autotask_failed_window=' || TO_CHAR(COUNT(*))
FROM   dba_autotask_job_history
WHERE  window_start_time > SYSTIMESTAMP - NUMTODSINTERVAL(&&LOOKBACK_HOURS, 'HOUR')
  AND  job_status <> 'SUCCEEDED';
SET HEADING ON

PROMPT === scheduler_job_failures.sql complete ===
