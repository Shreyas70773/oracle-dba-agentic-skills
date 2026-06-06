-- spa_run.sql
-- TIER: T2 | REVERSIBLE | run a SQL Performance Analyzer (SPA) trial + compare
-- Run via SQLcl saved connection dba_ai_conn:  @spa_run.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- LICENSING: SPA + SQL Tuning Sets require the Real Application Testing / Tuning Pack.
-- Gated behind --confirm-licensed in the wrapper.
--
-- What it does (DBMS_SQLPA): builds a SQL Performance Analyzer task over an existing
-- SQL Tuning Set (STS), runs ONE trial, and compares against a prior trial to produce
-- a before/after report. REVERSIBLE/contained: SPA *analyzes* SQL; by default it does
-- NOT change production plans. The trial that actually EXECUTES SQL is gated to the
-- EXPLAIN-only mode here unless the caller explicitly asks for TEST EXECUTE, which is
-- the workload-changing variant and should be run against a TEST system (see runbook).
--
-- Caller DEFINEs before running:
--   DEFINE SPA_TASK    = <task name>           (required; reused if it already exists)
--   DEFINE SPA_STS     = <sql tuning set name> (required; owner = connection user)
--   DEFINE SPA_TRIAL   = <trial/execution name>(required, e.g. before_change / after_change)
--   DEFINE SPA_METHOD  = EXPLAIN | TEST EXECUTE (default EXPLAIN — safe, no SQL run)
--   DEFINE SPA_COMPARE_TO = <other trial name> (optional; if set, also run a COMPARE)
--
-- Idempotent: if the task already exists it is reused; a trial of the same name is a
-- NOOP (we detect it in DBA_ADVISOR_EXECUTIONS and skip re-running).

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 1000
SET PAGESIZE 0
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE SPA_METHOD = EXPLAIN
DEFINE SPA_COMPARE_TO = ~NONE~
SET TERMOUT ON

PROMPT === SPA run : task=&SPA_TASK sts=&SPA_STS trial=&SPA_TRIAL method=&SPA_METHOD ===

DECLARE
  v_task    VARCHAR2(128) := '&SPA_TASK';
  v_sts     VARCHAR2(128) := '&SPA_STS';
  v_trial   VARCHAR2(128) := '&SPA_TRIAL';
  v_method  VARCHAR2(32)  := UPPER('&SPA_METHOD');
  v_cmpto   VARCHAR2(128) := '&SPA_COMPARE_TO';
  v_cnt     INTEGER;
BEGIN
  IF v_method NOT IN ('EXPLAIN','TEST EXECUTE') THEN
    RAISE_APPLICATION_ERROR(-20050,'SPA_METHOD must be EXPLAIN or TEST EXECUTE');
  END IF;

  -- Create the SPA task over the STS if it does not already exist (idempotent).
  SELECT COUNT(*) INTO v_cnt FROM dba_advisor_tasks
   WHERE task_name = v_task AND advisor_name = 'SQL Performance Analyzer';
  IF v_cnt = 0 THEN
    v_task := DBMS_SQLPA.CREATE_ANALYSIS_TASK(sqlset_name => v_sts, task_name => v_task);
    DBMS_OUTPUT.PUT_LINE('OK: created SPA task '||v_task||' over STS '||v_sts||'.');
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOOP: SPA task '||v_task||' already exists; reusing.');
  END IF;

  -- Run the trial unless a trial of this name already ran (idempotent).
  SELECT COUNT(*) INTO v_cnt FROM dba_advisor_executions
   WHERE task_name = v_task AND execution_name = v_trial;
  IF v_cnt = 0 THEN
    -- EXECUTION_TYPE: 'EXPLAIN PLAN' (no SQL execution) or 'TEST EXECUTE' (runs SQL).
    DBMS_SQLPA.EXECUTE_ANALYSIS_TASK(
      task_name      => v_task,
      execution_type => CASE WHEN v_method='EXPLAIN' THEN 'EXPLAIN PLAN' ELSE 'TEST EXECUTE' END,
      execution_name => v_trial);
    DBMS_OUTPUT.PUT_LINE('OK: ran SPA trial '||v_trial||' ('||v_method||').');
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOOP: SPA trial '||v_trial||' already exists; not re-run.');
  END IF;

  -- Optional comparison run between two trials.
  IF v_cmpto <> '~NONE~' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_advisor_executions
     WHERE task_name = v_task AND execution_name = v_trial||'_vs_'||v_cmpto;
    IF v_cnt = 0 THEN
      DBMS_SQLPA.EXECUTE_ANALYSIS_TASK(
        task_name      => v_task,
        execution_type => 'COMPARE PERFORMANCE',
        execution_name => v_trial||'_vs_'||v_cmpto,
        execution_params => DBMS_ADVISOR.ARGLIST(
                              'execution_name1', v_cmpto,
                              'execution_name2', v_trial,
                              'comparison_metric','elapsed_time'));
      DBMS_OUTPUT.PUT_LINE('OK: compared '||v_cmpto||' vs '||v_trial||' on elapsed_time.');
    ELSE
      DBMS_OUTPUT.PUT_LINE('NOOP: comparison '||v_trial||'_vs_'||v_cmpto||' already exists.');
    END IF;
  END IF;
END;
/

-- Stream the SPA report (the comparison if one was produced, else the trial summary).
PROMPT
PROMPT === SPA report ===
SELECT DBMS_SQLPA.REPORT_ANALYSIS_TASK(
         task_name => '&SPA_TASK',
         type      => 'TEXT',
         level     => 'TYPICAL',
         section   => 'ALL') AS spa_report
FROM   dual;

PROMPT === spa_run.sql complete ===
