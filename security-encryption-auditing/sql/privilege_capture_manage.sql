-- privilege_capture_manage.sql
-- TIER: T2 | REVERSIBLE | create+enable / disable+generate a Privilege Analysis capture
-- Run via SQLcl saved connection dba_ai_conn (DEFINEs supplied by the wrapper):
--   DEFINE CAP_NAME=APP_LEAST_PRIV
--   DEFINE CAP_ACTION=START | STOP        (START = create if absent + enable; STOP = disable + generate result)
--   @privilege_capture_manage.sql
-- Runs on Oracle 19c and 23ai EE. No secrets. Idempotent:
--   START: if the named capture already exists and is enabled -> no-op.
--   STOP : if not enabled -> just (re)generate the result set; safe to repeat.
-- Reversible: a capture only RECORDS privilege usage; it grants/revokes nothing.
-- Dropping/cleanup is operator-driven (see runbook), this script never drops.

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE CAP_NAME   = APP_LEAST_PRIV
DEFINE CAP_ACTION = START

DECLARE
  v_name    VARCHAR2(128) := UPPER('&CAP_NAME');
  v_action  VARCHAR2(16)  := UPPER('&CAP_ACTION');
  v_exists  PLS_INTEGER;
  v_enabled VARCHAR2(8);
BEGIN
  SELECT COUNT(*) INTO v_exists FROM dba_priv_captures WHERE name = v_name;
  IF v_exists > 0 THEN
    SELECT enabled INTO v_enabled FROM dba_priv_captures WHERE name = v_name;
  ELSE
    v_enabled := 'NO';
  END IF;

  IF v_action = 'START' THEN
    IF v_exists = 0 THEN
      -- G_DATABASE = whole-DB context capture (least-privilege baseline).
      DBMS_PRIVILEGE_CAPTURE.CREATE_CAPTURE(
        name        => v_name,
        description => 'Least-privilege analysis capture managed by oracle-dba-security',
        type        => DBMS_PRIVILEGE_CAPTURE.G_DATABASE);
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_created=YES');
    ELSE
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_created=NO_ALREADY_EXISTS');
    END IF;

    IF v_enabled = 'YES' THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_enabled=NOOP_ALREADY_ENABLED');
    ELSE
      DBMS_PRIVILEGE_CAPTURE.ENABLE_CAPTURE(name => v_name);
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_enabled=YES');
    END IF;

  ELSIF v_action = 'STOP' THEN
    IF v_exists = 0 THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_enabled=NOOP_NO_SUCH_CAPTURE');
    ELSE
      IF v_enabled = 'YES' THEN
        DBMS_PRIVILEGE_CAPTURE.DISABLE_CAPTURE(name => v_name);
        DBMS_OUTPUT.PUT_LINE('KEYVAL capture_disabled=YES');
      ELSE
        DBMS_OUTPUT.PUT_LINE('KEYVAL capture_disabled=NOOP_ALREADY_DISABLED');
      END IF;
      -- (Re)generate the USED/UNUSED result tables for reporting. Idempotent.
      DBMS_PRIVILEGE_CAPTURE.GENERATE_RESULT(name => v_name);
      DBMS_OUTPUT.PUT_LINE('KEYVAL capture_result_generated=YES');
    END IF;

  ELSE
    RAISE_APPLICATION_ERROR(-20001, 'CAP_ACTION must be START or STOP, got: ' || v_action);
  END IF;
END;
/

PROMPT === privilege_capture_manage.sql complete ===
