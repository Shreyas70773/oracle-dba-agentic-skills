-- baseline_manage.sql
-- TIER: T2 | REVERSIBLE | SQL Plan Baseline management actions (REVERSIBLE toggles/loads ONLY)
-- Run via the wrapper scripts/baseline_manage.sh / .ps1 (NOT @-ed directly).
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- Uses DBMS_SPM. Every action here is REVERSIBLE: ENABLE/DISABLE/FIX/UNFIX are state
-- toggles you can flip back, and LOAD_* only ADDS plans (a superset that can be
-- disabled). The wrapper enforces --dry-run default, --execute to act, and a postcheck.
--
-- DROP IS NOT HANDLED HERE. Dropping a baseline is NOT trivially reversible (the
-- accepted plan can be lost if it is no longer in cursor cache / AWR) and is therefore
-- classified TIER 3 / DESTRUCTIVE. It is approval-token gated and lives in the runbook:
--   references/runbooks.md#baseline-drop
-- Passing SPB_ACTION=DROP to this SQL raises an error pointing at that runbook.
--
-- Caller DEFINEs before running:
--   DEFINE SPB_ACTION   = LOAD_CACHE | LOAD_AWR | ENABLE | DISABLE | FIX | UNFIX
--   For LOAD_CACHE:   DEFINE SPB_SQLID = <sql_id>
--   For LOAD_AWR:     DEFINE SPB_SQLID = <sql_id>   DEFINE SPB_BEGIN_SNAP=<n> DEFINE SPB_END_SNAP=<n>
--   For ENABLE/DISABLE/FIX/UNFIX: DEFINE SPB_SQLHANDLE=<sql_handle> DEFINE SPB_PLANNAME=<plan_name|ALL>
--
-- Idempotency: LOAD reports how many plans were added (0 == already present / none
-- found -> effectively a no-op). ENABLE/DISABLE/FIX/UNFIX are state toggles, safe to
-- re-run.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE SPB_SQLID = ~NONE~
DEFINE SPB_SQLHANDLE = ~NONE~
DEFINE SPB_PLANNAME = ALL
DEFINE SPB_BEGIN_SNAP = 0
DEFINE SPB_END_SNAP = 0
SET TERMOUT ON

PROMPT === Baseline manage : action=&SPB_ACTION handle=&SPB_SQLHANDLE plan=&SPB_PLANNAME sqlid=&SPB_SQLID ===

DECLARE
  v_action   VARCHAR2(20)  := UPPER('&SPB_ACTION');
  v_sqlid    VARCHAR2(20)  := '&SPB_SQLID';
  v_handle   VARCHAR2(64)  := '&SPB_SQLHANDLE';
  v_plan     VARCHAR2(40)  := '&SPB_PLANNAME';
  v_bsnap    NUMBER        := TO_NUMBER('&SPB_BEGIN_SNAP');
  v_esnap    NUMBER        := TO_NUMBER('&SPB_END_SNAP');
  v_n        PLS_INTEGER;
  v_planarg  VARCHAR2(40);
BEGIN
  -- NULL the "ALL" sentinel so DBMS_SPM treats it as "all plans for this handle".
  IF UPPER(v_plan) = 'ALL' THEN v_planarg := NULL; ELSE v_planarg := v_plan; END IF;

  IF v_action = 'LOAD_CACHE' THEN
    IF v_sqlid = '~NONE~' THEN RAISE_APPLICATION_ERROR(-20040,'SPB_SQLID required for LOAD_CACHE'); END IF;
    v_n := DBMS_SPM.LOAD_PLANS_FROM_CURSOR_CACHE(sql_id => v_sqlid);
    DBMS_OUTPUT.PUT_LINE('OK: loaded '||v_n||' plan(s) from cursor cache for sql_id '||v_sqlid||'.');

  ELSIF v_action = 'LOAD_AWR' THEN
    IF v_sqlid = '~NONE~' THEN RAISE_APPLICATION_ERROR(-20041,'SPB_SQLID required for LOAD_AWR'); END IF;
    IF v_bsnap = 0 OR v_esnap = 0 THEN RAISE_APPLICATION_ERROR(-20042,'SPB_BEGIN_SNAP/SPB_END_SNAP required for LOAD_AWR'); END IF;
    v_n := DBMS_SPM.LOAD_PLANS_FROM_AWR(
             begin_snap => v_bsnap, end_snap => v_esnap, basic_filter => 'sql_id='''||v_sqlid||'''');
    DBMS_OUTPUT.PUT_LINE('OK: loaded '||v_n||' plan(s) from AWR for sql_id '||v_sqlid||'.');

  ELSIF v_action IN ('ENABLE','DISABLE','FIX','UNFIX') THEN
    IF v_handle = '~NONE~' THEN RAISE_APPLICATION_ERROR(-20043,'SPB_SQLHANDLE required for '||v_action); END IF;
    v_n := DBMS_SPM.ALTER_SQL_PLAN_BASELINE(
             sql_handle      => v_handle,
             plan_name       => v_planarg,
             attribute_name  => CASE WHEN v_action IN ('ENABLE','DISABLE') THEN 'enabled' ELSE 'fixed' END,
             attribute_value => CASE WHEN v_action IN ('ENABLE','FIX') THEN 'YES' ELSE 'NO' END);
    DBMS_OUTPUT.PUT_LINE('OK: '||v_action||' applied to '||v_n||' plan(s) for handle '||v_handle||'.');

  ELSIF v_action = 'DROP' THEN
    -- DROP is TIER 3 / DESTRUCTIVE and is NOT performed by this T2 SQL. Dropping a
    -- baseline can permanently lose the accepted plan. Use the approval-token-gated
    -- runbook instead (it captures the plan first, then drops).
    RAISE_APPLICATION_ERROR(-20044,
      'SPB_ACTION=DROP is TIER 3 / DESTRUCTIVE and is NOT handled here. '||
      'Follow references/runbooks.md#baseline-drop (require_approval_token).');

  ELSE
    RAISE_APPLICATION_ERROR(-20045,'SPB_ACTION must be LOAD_CACHE|LOAD_AWR|ENABLE|DISABLE|FIX|UNFIX (DROP is T3: see runbooks.md#baseline-drop)');
  END IF;
END;
/

-- Echo the affected baselines for the postcheck.
PROMPT
PROMPT === Resulting baselines (filtered) ===
COLUMN sql_handle FORMAT A30
COLUMN plan_name  FORMAT A30
COLUMN enabled    FORMAT A4 HEADING 'ENA'
COLUMN accepted   FORMAT A4 HEADING 'ACC'
COLUMN fixed      FORMAT A4 HEADING 'FIX'
SELECT sql_handle, plan_name, enabled, accepted, fixed
FROM   dba_sql_plan_baselines
WHERE  ('&SPB_SQLHANDLE' = '~NONE~' OR sql_handle = '&SPB_SQLHANDLE')
ORDER  BY sql_handle, plan_name
FETCH FIRST 50 ROWS ONLY;

PROMPT === baseline_manage.sql complete ===
