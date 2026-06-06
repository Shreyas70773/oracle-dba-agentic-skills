-- job_failure_remediate.sql
-- TIER: T2 | REVERSIBLE | clear a BROKEN/FAILED job's failure state and re-enable (idempotent)
-- Run via SQLcl saved connection dba_ai_conn. The .sh/.ps1 wrapper DEFINEs:
--   JOB_OWNER, JOB_NAME
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- WHAT IT DOES (reversible, low blast radius): a job that hit max_failures goes
-- BROKEN/DISABLED. After the operator has fixed the ROOT CAUSE (diagnosed via
-- job_failure_diagnose.sql), this re-ENABLEs the job so the scheduler resumes it
-- on its normal schedule. It does NOT force an immediate run, does NOT change the
-- job action, and does NOT drop anything. Re-running when already ENABLED/RUNNING
-- is a no-op (state=already_enabled).
--
-- REVERSIBLE: to undo, DBMS_SCHEDULER.DISABLE the job again (the wrapper's rollback
-- note). No secrets.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE JOB_OWNER = "&JOB_OWNER"
DEFINE JOB_NAME  = "&JOB_NAME"

DECLARE
  l_owner  VARCHAR2(128) := UPPER('&JOB_OWNER');
  l_name   VARCHAR2(128) := UPPER('&JOB_NAME');
  l_full   VARCHAR2(257) := UPPER('&JOB_OWNER') || '.' || UPPER('&JOB_NAME');
  l_state  dba_scheduler_jobs.state%TYPE;
  l_enabled dba_scheduler_jobs.enabled%TYPE;
  l_exists PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO l_exists
  FROM   dba_scheduler_jobs WHERE owner = l_owner AND job_name = l_name;
  IF l_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20821, 'job ' || l_full || ' not found; nothing to remediate.');
  END IF;

  SELECT state, enabled INTO l_state, l_enabled
  FROM   dba_scheduler_jobs WHERE owner = l_owner AND job_name = l_name;
  DBMS_OUTPUT.PUT_LINE('KEYVAL pre_state=' || l_state);
  DBMS_OUTPUT.PUT_LINE('KEYVAL pre_enabled=' || l_enabled);

  IF l_state = 'RUNNING' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL remediate_state=running_skip');
    DBMS_OUTPUT.PUT_LINE('RESULT: job ' || l_full || ' is RUNNING; not touching a live run (no-op). Re-check after it finishes.');
    RETURN;
  END IF;

  IF l_enabled = 'TRUE' AND l_state NOT IN ('BROKEN', 'FAILED') THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL remediate_state=already_enabled');
    DBMS_OUTPUT.PUT_LINE('RESULT: job ' || l_full || ' already ENABLED and not broken; no change (idempotent no-op).');
    RETURN;
  END IF;

  -- Re-enable resets the BROKEN flag and resumes the schedule. This is the
  -- sanctioned, reversible recovery for a job that tripped max_failures AFTER the
  -- underlying cause is fixed.
  DBMS_SCHEDULER.ENABLE(l_full);

  FOR r IN (SELECT state, enabled,
                   TO_CHAR(next_run_date,'YYYY-MM-DD HH24:MI:SS') nrd
            FROM dba_scheduler_jobs WHERE owner=l_owner AND job_name=l_name) LOOP
    DBMS_OUTPUT.PUT_LINE('KEYVAL post_state=' || r.state);
    DBMS_OUTPUT.PUT_LINE('KEYVAL post_enabled=' || r.enabled);
    DBMS_OUTPUT.PUT_LINE('KEYVAL next_run_date=' || NVL(r.nrd, 'NULL'));
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('KEYVAL remediate_state=re_enabled');
  DBMS_OUTPUT.PUT_LINE('RESULT: job ' || l_full || ' re-enabled; failure state cleared. To undo: DBMS_SCHEDULER.DISABLE.');
END;
/

PROMPT === job_failure_remediate.sql complete ===
