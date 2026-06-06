-- create_external_job.sql
-- TIER: T2 | REVERSIBLE | create an EXTERNAL (OS executable) DBMS_SCHEDULER job (idempotent)
-- Run via SQLcl saved connection dba_ai_conn. The .sh/.ps1 wrapper DEFINEs:
--   JOB_OWNER, JOB_NAME, EXECUTABLE (full path to the OS program),
--   ARGUMENTS (comma-separated argv, may be empty), CREDENTIAL_NAME,
--   REPEAT_INTERVAL, JOB_CLASS, ENABLED, COMMENTS
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- SECURITY: an external job runs an OS program as the OS user behind a SCHEDULER
-- CREDENTIAL. The credential MUST already exist (created out of band from the
-- Oracle Wallet / a secured DBMS_CREDENTIAL.CREATE_CREDENTIAL run) — this script
-- NEVER creates a credential and NEVER embeds an OS password. A NULL/blank
-- credential is REJECTED so we never fall back to the (insecure, deprecated)
-- run-as-oracle-owner path. job_type is EXECUTABLE; the EXECUTABLE is a full path.
--
-- IDEMPOTENT: existing owner.name -> NO change, state=exists. Never DROPs.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET DEFINE ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE JOB_OWNER       = "&JOB_OWNER"
DEFINE JOB_NAME        = "&JOB_NAME"
DEFINE EXECUTABLE      = "&EXECUTABLE"
DEFINE ARGUMENTS       = "&ARGUMENTS"
DEFINE CREDENTIAL_NAME = "&CREDENTIAL_NAME"
DEFINE REPEAT_INTERVAL = "&REPEAT_INTERVAL"
DEFINE JOB_CLASS       = "&JOB_CLASS"
DEFINE ENABLED         = "&ENABLED"
DEFINE COMMENTS        = "&COMMENTS"

DECLARE
  l_owner   VARCHAR2(128) := UPPER('&JOB_OWNER');
  l_name    VARCHAR2(128) := UPPER('&JOB_NAME');
  l_full    VARCHAR2(257) := UPPER('&JOB_OWNER') || '.' || UPPER('&JOB_NAME');
  l_cred    VARCHAR2(128) := '&CREDENTIAL_NAME';
  l_args    VARCHAR2(4000):= '&ARGUMENTS';
  l_enabled BOOLEAN := (UPPER('&ENABLED') = 'TRUE');
  l_exists  PLS_INTEGER;
  l_credcnt PLS_INTEGER;
  l_argn    PLS_INTEGER := 0;
  l_arg     VARCHAR2(4000);
  l_rest    VARCHAR2(4000);
BEGIN
  -- Refuse to create an external job without a real, pre-existing credential.
  IF l_cred IS NULL OR TRIM(l_cred) IS NULL OR UPPER(l_cred) IN ('NONE','TODO','CHANGE_ME') THEN
    RAISE_APPLICATION_ERROR(-20801,
      'CREDENTIAL_NAME is required for an external job and must already exist; ' ||
      'create it out of band (DBMS_CREDENTIAL) from the wallet. No OS password is ever embedded.');
  END IF;

  SELECT COUNT(*) INTO l_credcnt
  FROM   dba_scheduler_credentials
  WHERE  credential_name = UPPER(l_cred);
  IF l_credcnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20802,
      'SCHEDULER credential ' || UPPER(l_cred) || ' not found. Create it first (out of band); '
      || 'this script never creates credentials or embeds OS passwords.');
  END IF;

  SELECT COUNT(*) INTO l_exists
  FROM   dba_scheduler_jobs
  WHERE  owner = l_owner AND job_name = l_name;
  IF l_exists > 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=exists');
    DBMS_OUTPUT.PUT_LINE('RESULT: external job ' || l_full || ' already exists; no change made (idempotent no-op).');
    RETURN;
  END IF;

  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => l_full,
    job_type        => 'EXECUTABLE',
    job_action      => '&EXECUTABLE',
    start_date      => SYSTIMESTAMP,
    repeat_interval => '&REPEAT_INTERVAL',
    job_class       => '&JOB_CLASS',
    enabled         => FALSE,
    auto_drop       => FALSE,
    comments        => '&COMMENTS'
  );

  -- Bind the OS credential (never an inline password).
  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'credential_name', UPPER(l_cred));

  -- Parse comma-separated ARGUMENTS into positional argv, if any.
  l_rest := l_args;
  WHILE l_rest IS NOT NULL AND LENGTH(TRIM(l_rest)) > 0 LOOP
    l_argn := l_argn + 1;
    IF INSTR(l_rest, ',') > 0 THEN
      l_arg  := SUBSTR(l_rest, 1, INSTR(l_rest, ',') - 1);
      l_rest := SUBSTR(l_rest, INSTR(l_rest, ',') + 1);
    ELSE
      l_arg  := l_rest;
      l_rest := NULL;
    END IF;
    DBMS_SCHEDULER.SET_JOB_ARGUMENT_VALUE(l_full, l_argn, TRIM(l_arg));
  END LOOP;
  IF l_argn > 0 THEN
    DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'number_of_arguments', l_argn);
  END IF;

  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'max_failures', 3);
  DBMS_SCHEDULER.SET_ATTRIBUTE(l_full, 'logging_level', DBMS_SCHEDULER.LOGGING_RUNS);

  IF l_enabled THEN
    DBMS_SCHEDULER.ENABLE(l_full);
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=created_enabled');
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL job_state=created_disabled');
  END IF;
  DBMS_OUTPUT.PUT_LINE('RESULT: external job ' || l_full || ' created (credential=' || UPPER(l_cred) ||
    ', args=' || l_argn || ', enabled=' || CASE WHEN l_enabled THEN 'TRUE' ELSE 'FALSE' END || ').');
END;
/

PROMPT === create_external_job.sql complete ===
