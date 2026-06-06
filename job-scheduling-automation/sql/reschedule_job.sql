-- reschedule_job.sql
-- TIER: T2 | REVERSIBLE | change a DBMS_SCHEDULER job's repeat_interval (idempotent)
-- Run via SQLcl saved connection dba_ai_conn. The .sh/.ps1 wrapper DEFINEs:
--   JOB_OWNER, JOB_NAME, NEW_INTERVAL (new calendaring/repeat_interval string)
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- IDEMPOTENT: if repeat_interval already equals NEW_INTERVAL, NO change is made
-- (state=already_set). Reversible: re-run with the previous interval to revert
-- (the wrapper logs the OLD interval before changing so it can be reverted).
-- Changing repeat_interval recomputes next_run_date. No secrets.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE JOB_OWNER    = "&JOB_OWNER"
DEFINE JOB_NAME     = "&JOB_NAME"
DEFINE NEW_INTERVAL = "&NEW_INTERVAL"

DECLARE
  l_owner  VARCHAR2(128) := UPPER('&JOB_OWNER');
  l_name   VARCHAR2(128) := UPPER('&JOB_NAME');
  l_full   VARCHAR2(257) := UPPER('&JOB_OWNER') || '.' || UPPER('&JOB_NAME');
  l_new    VARCHAR2(4000):= '&NEW_INTERVAL';
  l_cur    dba_scheduler_jobs.repeat_interval%TYPE;
  l_exists PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO l_exists
  FROM   dba_scheduler_jobs WHERE owner = l_owner AND job_name = l_name;
  IF l_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20811, 'job ' || l_full || ' not found; nothing to reschedule.');
  END IF;

  SELECT repeat_interval INTO l_cur
  FROM   dba_scheduler_jobs WHERE owner = l_owner AND job_name = l_name;

  -- Emit current value so the wrapper can record/revert.
  DBMS_OUTPUT.PUT_LINE('KEYVAL old_interval=' || NVL(l_cur, 'NULL'));

  IF l_cur IS NOT NULL AND TRIM(l_cur) = TRIM(l_new) THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL reschedule_state=already_set');
    DBMS_OUTPUT.PUT_LINE('RESULT: repeat_interval already equals requested value; no change (idempotent no-op).');
    RETURN;
  END IF;

  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'repeat_interval', l_new);

  DBMS_OUTPUT.PUT_LINE('KEYVAL reschedule_state=changed');
  DBMS_OUTPUT.PUT_LINE('KEYVAL new_interval=' || l_new);
  FOR r IN (SELECT TO_CHAR(next_run_date, 'YYYY-MM-DD HH24:MI:SS') nrd
            FROM dba_scheduler_jobs WHERE owner=l_owner AND job_name=l_name) LOOP
    DBMS_OUTPUT.PUT_LINE('KEYVAL next_run_date=' || r.nrd);
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('RESULT: repeat_interval of ' || l_full || ' updated; next_run_date recomputed.');
END;
/

PROMPT === reschedule_job.sql complete ===
