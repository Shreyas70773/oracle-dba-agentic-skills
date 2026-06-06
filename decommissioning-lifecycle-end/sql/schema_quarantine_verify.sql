-- schema_quarantine_verify.sql
-- TIER: T1 | OBSERVE | postcheck: confirm a schema is LOCKED (quarantined)
-- Run via SQLcl saved connection dba_ai_conn. The wrapper DEFINEs &QUARANTINE_USER:
--   @schema_quarantine_verify.sql
-- Exits FAILURE (non-zero) if the named schema is NOT locked, so the wrapper's
-- postcheck fails closed. Runs on Oracle 19c and 23ai.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_user   VARCHAR2(128) := UPPER('&QUARANTINE_USER');
  v_status dba_users.account_status%TYPE;
BEGIN
  SELECT account_status INTO v_status FROM dba_users WHERE username = v_user;
  DBMS_OUTPUT.PUT_LINE('KEYVAL account_status_after=' || v_status);
  IF v_status NOT LIKE 'LOCKED%' THEN
    RAISE_APPLICATION_ERROR(-20013,
      'Quarantine verify FAILED: ' || v_user || ' status is ' || v_status ||
      ' (expected LOCKED).');
  END IF;
  DBMS_OUTPUT.PUT_LINE('VERIFY=OK user=' || v_user || ' status=' || v_status);
EXCEPTION
  WHEN NO_DATA_FOUND THEN
    RAISE_APPLICATION_ERROR(-20014, 'Quarantine verify: schema ' || v_user ||
      ' not found.');
END;
/

PROMPT === schema_quarantine_verify.sql complete ===
