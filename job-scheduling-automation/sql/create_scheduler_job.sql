-- create_scheduler_job.sql
-- TIER: T2 | REVERSIBLE | create a PL/SQL-block DBMS_SCHEDULER job (idempotent)
-- Run via SQLcl saved connection dba_ai_conn. The .sh/.ps1 wrapper DEFINEs:
--   JOB_OWNER, JOB_NAME, JOB_ACTION (PL/SQL block / stored proc call),
--   REPEAT_INTERVAL (calendaring string), JOB_CLASS, AUTO_DROP, ENABLED, COMMENTS
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- IDEMPOTENT: if a job with the same owner.name already exists this script makes
-- NO change and reports state=exists (the wrapper treats that as outcome=noop).
-- It never DROPs an existing job (drop is a T3 runbook action). No secrets; the
-- job runs as the connected schema user — no credentials embedded.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE JOB_OWNER      = "&JOB_OWNER"
DEFINE JOB_NAME       = "&JOB_NAME"
DEFINE JOB_ACTION     = "&JOB_ACTION"
DEFINE REPEAT_INTERVAL= "&REPEAT_INTERVAL"
DEFINE JOB_CLASS      = "&JOB_CLASS"
DEFINE AUTO_DROP      = "&AUTO_DROP"
DEFINE ENABLED        = "&ENABLED"
DEFINE COMMENTS       = "&COMMENTS"

DECLARE
  l_owner    VARCHAR2(128) := UPPER('&JOB_OWNER');
  l_name     VARCHAR2(128) := UPPER('&JOB_NAME');
  l_full     VARCHAR2(257) := UPPER('&JOB_OWNER') || '.' || UPPER('&JOB_NAME');
  l_exists   PLS_INTEGER;
  l_autodrop BOOLEAN := (UPPER('&AUTO_DROP') = 'TRUE');
  l_enabled  BOOLEAN := (UPPER('&ENABLED')   = 'TRUE');
BEGIN
  SELECT COUNT(*) INTO l_exists
  FROM   dba_scheduler_jobs
  WHERE  owner = l_owner AND job_name = l_name;

  IF l_exists > 0 THEN
    -- Already present: do NOT mutate. Idempotent no-op.
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=exists');
    DBMS_OUTPUT.PUT_LINE('RESULT: job ' || l_full || ' already exists; no change made (idempotent no-op).');
    RETURN;
  END IF;

  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => l_full,
    job_type        => 'PLSQL_BLOCK',
    job_action      => '&JOB_ACTION',
    start_date      => SYSTIMESTAMP,
    repeat_interval => '&REPEAT_INTERVAL',
    job_class       => '&JOB_CLASS',
    enabled         => FALSE,            -- enable explicitly below after attrs set
    auto_drop       => l_autodrop,
    comments        => '&COMMENTS'
  );

  -- Conservative defaults: bounded retries, restartable, logging on.
  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'max_failures', 3);
  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'restartable',  TRUE);
  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'logging_level', DBMS_SCHEDULER.LOGGING_RUNS);

  IF l_enabled THEN
    DBMS_SCHEDULER.ENABLE(l_full);
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=created_enabled');
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=created_disabled');
  END IF;

  DBMS_OUTPUT.PUT_LINE('RESULT: job ' || l_full || ' created (auto_drop=' ||
    CASE WHEN l_autodrop THEN 'TRUE' ELSE 'FALSE' END ||
    ', enabled=' || CASE WHEN l_enabled THEN 'TRUE' ELSE 'FALSE' END || ').');
END;
/

PROMPT === create_scheduler_job.sql complete ===
