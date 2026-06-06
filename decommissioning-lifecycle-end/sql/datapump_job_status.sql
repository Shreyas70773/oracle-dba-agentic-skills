-- datapump_job_status.sql
-- TIER: T1 | OBSERVE | postcheck: confirm a Data Pump job reached a terminal state
-- Run via SQLcl saved connection dba_ai_conn. The wrapper binds :dp_job first:
--   VARIABLE dp_job VARCHAR2(128)
--   EXEC :dp_job := 'DP_ARCHIVE_...';
--   @datapump_job_status.sql
-- Exits FAILURE (exit 7 = ERR_POSTCHECK) if the named job still exists in a
-- NON-terminal state (i.e. did not complete cleanly). A row that is absent (Data
-- Pump removes a master table on clean success) or 'NOT RUNNING'/'COMPLETED' passes.
-- Runs on Oracle 19c and 23ai (DBA_DATAPUMP_JOBS is stable across both).

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 7
WHENEVER OSERROR  EXIT 7

DECLARE
  v_state  dba_datapump_jobs.state%TYPE;
  v_name   VARCHAR2(128) := UPPER(:dp_job);
BEGIN
  BEGIN
    SELECT state INTO v_state
      FROM dba_datapump_jobs
     WHERE job_name = v_name
       AND ROWNUM = 1;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      -- Master table gone => job completed and self-cleaned. PASS.
      DBMS_OUTPUT.PUT_LINE('KEYVAL dp_job_state=ABSENT_CLEAN');
      DBMS_OUTPUT.PUT_LINE('VERIFY=OK job=' || v_name);
      RETURN;
  END;

  DBMS_OUTPUT.PUT_LINE('KEYVAL dp_job_state=' || v_state);
  IF v_state NOT IN ('COMPLETED','NOT RUNNING') THEN
    RAISE_APPLICATION_ERROR(-20041,
      'Data Pump job ' || v_name || ' in non-terminal state: ' || v_state || '.');
  END IF;
  DBMS_OUTPUT.PUT_LINE('VERIFY=OK job=' || v_name || ' state=' || v_state);
END;
/

PROMPT === datapump_job_status.sql complete ===
