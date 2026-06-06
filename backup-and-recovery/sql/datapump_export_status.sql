-- TIER: T1 | OBSERVE | read-only Data Pump job status (postcheck for export/import)
-- Run via: connect_db backup dp-export-postcheck "<preamble> @sql/datapump_export_status.sql"
--
-- The caller MUST set the bind :dp_job in a preamble before @-ing this script,
-- e.g. (job-scoped postcheck):
--     VARIABLE dp_job VARCHAR2(128)
--     EXEC :dp_job := 'DP_EXP_SCHEMAS_20260603';
--     @sql/datapump_export_status.sql
--   or (plain monitoring, no job assertion):
--     VARIABLE dp_job VARCHAR2(128)
--     @sql/datapump_export_status.sql
-- Using a bind (not a &substitution variable) keeps this fully non-interactive:
-- it never prompts, whether or not a job name was supplied.
--
-- Reports active/recent Data Pump jobs from DBA_DATAPUMP_JOBS. Changes nothing.
-- Stable across 19c and 23ai.
--
-- Postcheck semantics: when :dp_job is non-NULL, this script raises a SQLcl error
-- (exit 7 = ERR_POSTCHECK) if that job still exists in a non-terminal state
-- (anything other than COMPLETED, e.g. EXECUTING / DEFINING / STOP PENDING /
-- NOT RUNNING). A clean export/import leaves the job row absent (Data Pump drops
-- the master table on success), or in state COMPLETED — both pass. Matching is on
-- the JOB_NAME, not the mere presence of any non-EXECUTING line.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT 7

COLUMN owner_name   FORMAT A20
COLUMN job_name     FORMAT A30
COLUMN operation    FORMAT A12
COLUMN job_mode     FORMAT A12
COLUMN state        FORMAT A18
COLUMN degree       FORMAT 9999

PROMPT === Data Pump jobs (DBA_DATAPUMP_JOBS) ===

SELECT owner_name, job_name, operation, job_mode, state, degree
FROM   dba_datapump_jobs
ORDER  BY owner_name, job_name;

-- Job-specific terminal-state gate. Only enforced when :dp_job is non-NULL/empty.
-- A job that is absent (cleaned up on success) OR in state COMPLETED passes;
-- any surviving row in a non-terminal state fails the postcheck (exit 7).
DECLARE
  v_job   VARCHAR2(128) := UPPER(TRIM(:dp_job));
  v_bad   INTEGER;
BEGIN
  IF v_job IS NULL OR v_job = '' THEN
    RETURN;  -- monitoring run, no job-specific assertion
  END IF;
  SELECT COUNT(*)
    INTO v_bad
    FROM dba_datapump_jobs
   WHERE UPPER(job_name) = v_job
     AND state NOT IN ('COMPLETED');
  IF v_bad > 0 THEN
    RAISE_APPLICATION_ERROR(-20040,
      'Data Pump job '||v_job||' is present in a non-terminal state '||
      '(not COMPLETED); postcheck failed.');
  END IF;
END;
/

PROMPT === end of Data Pump job status ===
