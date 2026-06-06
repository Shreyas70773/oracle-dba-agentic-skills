-- dbrm_plan_apply.sql
-- TIER: T2 | REVERSIBLE | activate a Database Resource Manager (DBRM) plan
-- Run via SQLcl saved connection dba_ai_conn:  @dbrm_plan_apply.sql "PLAN_NAME"
-- Mechanism: sqlcl-mcp (run-sql). REVERSIBLE: the previous plan name is printed so
-- the operator can re-activate it; setting the plan does not drop/alter the plan
-- definition, only which one is active. Idempotent: if the requested plan is
-- already active, it no-ops.
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard).
--
-- This is the IN-DB (intra-database) half of IORM. On Exadata the consumer-group
-- shares in this plan are honoured by the storage cells. The inter-database /
-- category IORM plan on the cells is host-side (scripts/configure_iorm.*).
--
-- SAFETY: this script ONLY activates an EXISTING plan via ALTER SYSTEM SET
-- RESOURCE_MANAGER_PLAN. It does NOT create/modify plan definitions (that is a
-- guarded change). Creating/altering DBRM plan definitions structurally is a T3
-- change -> references/runbooks.md#iorm-config. Pass the plan name as &1.
--
-- Usage from the wrapper script (dry-run prints the would-be ALTER and the current
-- plan; execute runs the ALTER). The script itself is safe: with no &1 it reports.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE plan_name = "&1"

PROMPT === Current active top plan BEFORE change (record this to roll back) ===
COLUMN name FORMAT A40
SELECT NVL((SELECT name FROM v$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') AS current_top_plan
FROM dual;

PROMPT === Requested plan must already EXIST (we never auto-create plan definitions) ===
SET HEADING OFF
SELECT CASE
         WHEN '&plan_name' IS NULL OR '&plan_name' = '' THEN
           'KEYVAL dbrm_apply=report_only (no plan name supplied)'
         WHEN EXISTS (SELECT 1 FROM dba_rsrc_plans WHERE UPPER(plan) = UPPER('&plan_name')) THEN
           'KEYVAL dbrm_plan_exists=YES plan=&plan_name'
         ELSE
           'KEYVAL dbrm_plan_exists=NO plan=&plan_name (create it first via runbook #iorm-config)'
       END
FROM dual;
SET HEADING ON

-- Activate ONLY if: a plan name was supplied, it exists, and it is not already active.
-- DBMS PL/SQL block keeps this idempotent and avoids changing anything when reporting.
SET SERVEROUTPUT ON
DECLARE
  v_req      VARCHAR2(128) := UPPER(TRIM('&plan_name'));
  v_current  VARCHAR2(128);
  v_exists   NUMBER;
BEGIN
  IF v_req IS NULL OR v_req = '' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL dbrm_apply_outcome=noop reason=no_plan_supplied');
    RETURN;
  END IF;

  SELECT COUNT(*) INTO v_exists FROM dba_rsrc_plans WHERE UPPER(plan) = v_req;
  IF v_exists = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL dbrm_apply_outcome=blocked reason=plan_not_found plan=' || v_req);
    RETURN;
  END IF;

  BEGIN
    SELECT UPPER(name) INTO v_current
    FROM   v$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_current := NULL;
  END;

  IF v_current = v_req THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL dbrm_apply_outcome=noop reason=already_active plan=' || v_req);
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER SYSTEM SET RESOURCE_MANAGER_PLAN = ''' || v_req || '''';
  DBMS_OUTPUT.PUT_LINE('KEYVAL dbrm_apply_outcome=ok plan=' || v_req ||
                       ' previous=' || NVL(v_current,'NONE'));
END;
/
SET SERVEROUTPUT OFF

PROMPT === Active top plan AFTER change (postcheck) ===
SELECT NVL((SELECT name FROM v$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE') AS active_top_plan
FROM dual;

PROMPT === dbrm_plan_apply.sql complete ===
