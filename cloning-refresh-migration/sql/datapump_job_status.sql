-- TIER: T1 | OBSERVE | read-only Data Pump job status (postcheck for import/refresh)
-- Run via:
--   connect_db cloning schema-refresh-postcheck \
--     "VARIABLE dp_job VARCHAR2(128)
--      EXEC :dp_job := 'DP_IMP_HR_20260605';
--      @sql/datapump_job_status.sql"
--
-- Reports active/recent Data Pump jobs from DBA_DATAPUMP_JOBS. Changes nothing.
-- Stable across 19c and 23ai.
--
-- Postcheck semantics: when bind :dp_job is non-NULL, this script raises a SQLcl
-- error (exit 7 = ERR_POSTCHECK) if that named job still exists in a non-terminal
-- state (anything other than COMPLETED). A clean import drops its master table on
-- success (row absent) or leaves it COMPLETED — both pass. Using a bind (not a
-- &substitution) keeps this non-interactive whether or not a job name is supplied.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT 7

COLUMN owner_name FORMAT A20
COLUMN job_name   FORMAT A30
COLUMN operation  FORMAT A12
COLUMN job_mode   FORMAT A12
COLUMN state      FORMAT A18
COLUMN degree     FORMAT 9999

PROMPT === Data Pump jobs (DBA_DATAPUMP_JOBS) ===
SELECT owner_name, job_name, operation, job_mode, state, degree
FROM   dba_datapump_jobs
ORDER  BY owner_name, job_name;

DECLARE
  v_job VARCHAR2(128) := UPPER(TRIM(:dp_job));
  v_bad INTEGER;
BEGIN
  IF v_job IS NULL OR v_job = '' THEN
    RETURN;  -- monitoring run, no job-specific assertion
  END IF;
  SELECT COUNT(*) INTO v_bad
  FROM   dba_datapump_jobs
  WHERE  UPPER(job_name) = v_job
  AND    state NOT IN ('COMPLETED');
  IF v_bad > 0 THEN
    RAISE_APPLICATION_ERROR(-20130,
      'Data Pump job '||v_job||' is present in a non-terminal state (not COMPLETED); postcheck failed.');
  END IF;
END;
/

PROMPT === end of Data Pump job status ===
