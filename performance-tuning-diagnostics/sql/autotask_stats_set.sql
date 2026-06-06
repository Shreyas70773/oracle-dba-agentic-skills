-- autotask_stats_set.sql
-- TIER: T2 | REVERSIBLE | enable/disable the automatic optimizer stats autotask
-- Run via SQLcl saved connection dba_ai_conn:  @autotask_stats_set.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- Toggles the "auto optimizer stats collection" client via DBMS_AUTO_TASK_ADMIN.
-- REVERSIBLE (re-run with the opposite state). Wrapper enforces --execute.
--
-- Caller DEFINEs before running:
--   DEFINE AUTOSTATS_STATE = ENABLE | DISABLE   (required)
--
-- Idempotent: if the autotask is already in the requested state -> NOOP (no change).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  c_client CONSTANT VARCHAR2(64) := 'auto optimizer stats collection';
  v_want   VARCHAR2(10) := UPPER('&AUTOSTATS_STATE');
  v_cur    VARCHAR2(10);
BEGIN
  IF v_want NOT IN ('ENABLE','DISABLE') THEN
    RAISE_APPLICATION_ERROR(-20020, 'AUTOSTATS_STATE must be ENABLE or DISABLE');
  END IF;

  SELECT status INTO v_cur FROM dba_autotask_client WHERE client_name = c_client;

  IF (v_want = 'ENABLE'  AND v_cur = 'ENABLED')
  OR (v_want = 'DISABLE' AND v_cur = 'DISABLED') THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: autotask "'||c_client||'" already '||v_cur||'.');
  ELSE
    IF v_want = 'ENABLE' THEN
      DBMS_AUTO_TASK_ADMIN.ENABLE(
        client_name => c_client, operation => NULL, window_name => NULL);
    ELSE
      DBMS_AUTO_TASK_ADMIN.DISABLE(
        client_name => c_client, operation => NULL, window_name => NULL);
    END IF;
    DBMS_OUTPUT.PUT_LINE('OK: autotask "'||c_client||'" set to '||v_want||'.');
  END IF;
END;
/

-- Echo resulting state for the postcheck.
COLUMN client_name FORMAT A40
COLUMN status FORMAT A10
SELECT client_name, status
FROM   dba_autotask_client
WHERE  client_name = 'auto optimizer stats collection';

PROMPT === autotask_stats_set.sql complete ===
