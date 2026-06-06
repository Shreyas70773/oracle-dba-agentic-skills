-- TIER: T2 | REVERSIBLE | clear the active CDB resource plan (back to no plan)
-- Run via: connect_db multitenant cdb-resmgr-off "@sql/cdb_resource_manager_deactivate.sql"
--          MUST run while connected to CDB$ROOT.
--
-- Behaviour (idempotent):
--   * If RESOURCE_MANAGER_PLAN is already empty -> NOOP.
--   * Else ALTER SYSTEM SET RESOURCE_MANAGER_PLAN = '' SCOPE=BOTH (clears active plan
--     without dropping its definition, so re-activation is a one-liner).
--
-- Reversible: re-activate by setting RESOURCE_MANAGER_PLAN back to the plan name
-- (cdb_resource_manager.sql with ACTIVATE=YES). The plan + directives are NOT
-- deleted by this script. Stable on 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cur VARCHAR2(128);
BEGIN
  SELECT value INTO v_cur FROM v$parameter WHERE name = 'resource_manager_plan';
  IF v_cur IS NULL OR LENGTH(v_cur) = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: no active RESOURCE_MANAGER_PLAN.');
  ELSE
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET RESOURCE_MANAGER_PLAN = '''' SCOPE=BOTH';
    DBMS_OUTPUT.PUT_LINE('OK: cleared active resource plan (was '||v_cur||').');
  END IF;
END;
/

SELECT name, value FROM v$parameter WHERE name = 'resource_manager_plan';
