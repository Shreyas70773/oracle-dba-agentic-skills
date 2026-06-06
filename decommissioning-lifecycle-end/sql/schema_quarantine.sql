-- schema_quarantine.sql
-- TIER: T2 | REVERSIBLE | locks + expires application schemas (no DROP)
-- Run via SQLcl saved connection dba_ai_conn. The wrapper DEFINEs &QUARANTINE_USER
-- and &DO_EXECUTE before invoking:  @schema_quarantine.sql
--   &QUARANTINE_USER : target schema name (already validated as oracle_maintained='N')
--   &DO_EXECUTE      : 'YES' to actually ALTER; anything else = preview only
--
-- Runs on Oracle 19c and 23ai, Enterprise Edition.
-- REVERSIBLE: ACCOUNT LOCK + PASSWORD EXPIRE quarantines a schema (no logins) WITHOUT
-- dropping any object. To reverse: ALTER USER <u> ACCOUNT UNLOCK; (data is untouched).
-- This SQL deliberately NEVER issues DROP USER — that is a T3 runbook action.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_user      VARCHAR2(128) := UPPER('&QUARANTINE_USER');
  v_exec      VARCHAR2(8)   := UPPER('&DO_EXECUTE');
  v_status    dba_users.account_status%TYPE;
  v_maint     dba_users.oracle_maintained%TYPE;
  v_objects   PLS_INTEGER;
BEGIN
  -- Guard 1: schema must exist.
  BEGIN
    SELECT account_status, oracle_maintained
      INTO v_status, v_maint
      FROM dba_users WHERE username = v_user;
  EXCEPTION
    WHEN NO_DATA_FOUND THEN
      RAISE_APPLICATION_ERROR(-20011, 'Schema ' || v_user || ' does not exist.');
  END;

  -- Guard 2: never quarantine an Oracle-maintained / dictionary account.
  IF v_maint = 'Y' THEN
    RAISE_APPLICATION_ERROR(-20012,
      'Refusing to quarantine Oracle-maintained schema ' || v_user || '.');
  END IF;

  SELECT COUNT(*) INTO v_objects FROM dba_objects WHERE owner = v_user;
  DBMS_OUTPUT.PUT_LINE('KEYVAL target_schema=' || v_user);
  DBMS_OUTPUT.PUT_LINE('KEYVAL account_status_before=' || v_status);
  DBMS_OUTPUT.PUT_LINE('KEYVAL owned_objects=' || v_objects);

  -- Idempotency: already LOCKED -> no-op.
  IF v_status LIKE 'LOCKED%' THEN
    DBMS_OUTPUT.PUT_LINE('OUTCOME=noop reason=already_locked');
    DBMS_OUTPUT.PUT_LINE('=== schema_quarantine.sql complete ===');
    RETURN;
  END IF;

  IF v_exec <> 'YES' THEN
    DBMS_OUTPUT.PUT_LINE('OUTCOME=preview action="ALTER USER ' || v_user ||
                         ' ACCOUNT LOCK PASSWORD EXPIRE"');
    DBMS_OUTPUT.PUT_LINE('=== schema_quarantine.sql complete ===');
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER USER ' || DBMS_ASSERT.ENQUOTE_NAME(v_user, FALSE) ||
                    ' ACCOUNT LOCK';
  EXECUTE IMMEDIATE 'ALTER USER ' || DBMS_ASSERT.ENQUOTE_NAME(v_user, FALSE) ||
                    ' PASSWORD EXPIRE';
  DBMS_OUTPUT.PUT_LINE('OUTCOME=ok action=locked_and_expired user=' || v_user);
END;
/

PROMPT === schema_quarantine.sql complete ===
