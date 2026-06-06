-- sql_tuning_advisor_run.sql
-- TIER: T2 | REVERSIBLE | create + execute a SQL Tuning Advisor task (analysis only)
-- Run via: connect_db perf sta-run "DEFINE SQL_ID=... \n@sql/sql_tuning_advisor_run.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- REQUIRES: Oracle Tuning Pack license. The dba_ai_conn user needs ADVISOR +
-- ADMINISTER SQL TUNING SET privileges (granted out of band, least-privilege).
--
-- Why this is only T2 (reversible) and NOT T3:
--   * It CREATES a tuning task and runs the advisor over ONE sql_id. This produces
--     RECOMMENDATIONS only — it does NOT alter any execution plan, create any
--     index, accept any SQL profile, or change any statistic. Nothing in the
--     workload changes. The only side effect is an advisor task in the data
--     dictionary, which this script drops on re-run (fully reversible / idempotent).
--   * APPLYING a recommendation (ACCEPT_SQL_PROFILE, CREATE INDEX, plan baseline)
--     is the structural/plan-changing step and is TIER 3 -> runbooks.md#sql-tuning-advisor.
--
-- Idempotency: uses a deterministic task name STA_<SQL_ID>. If a task with that
-- name already exists it is dropped first, so a re-run cleanly re-analyzes.
--
-- Caller DEFINEs (the wrapper passes these):
--   DEFINE SQL_ID = <sql_id>                  (required)
--   DEFINE TIME_LIMIT = 1800                  (optional, seconds; default 1800)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 0
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET TRIMSPOOL ON
SET VERIFY OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

-- SQL_ID and TIME_LIMIT are ALWAYS supplied by the wrapper (scripts/sql_tuning_advisor.*
-- via `DEFINE SQL_ID=... \n DEFINE TIME_LIMIT=... \n @<this file>`), which validates the
-- 13-char sql_id and the positive integer time_limit. Do NOT re-DEFINE them here: an
-- unconditional `DEFINE SQL_ID="&1"` would clobber the wrapper-supplied value with an
-- unset positional and break the sanctioned path.

DECLARE
  v_sql_id      VARCHAR2(30) := '&SQL_ID';
  v_task        VARCHAR2(64) := 'STA_' || '&SQL_ID';
  v_time_limit  PLS_INTEGER  := TO_NUMBER('&TIME_LIMIT');
  v_cnt         PLS_INTEGER;
  v_exists      PLS_INTEGER;
BEGIN
  IF v_sql_id IS NULL OR TRIM(v_sql_id) IS NULL THEN
    RAISE_APPLICATION_ERROR(-20001, 'SQL_ID is required (DEFINE SQL_ID=<sql_id>).');
  END IF;

  -- Confirm the sql_id is actually in the cursor cache / AWR before we burn an advisor run.
  SELECT COUNT(*) INTO v_cnt FROM v$sql WHERE sql_id = v_sql_id;
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('WARN: sql_id '||v_sql_id||' not currently in V$SQL; '||
                         'advisor will try AWR. If it is not in AWR either, the task will be empty.');
  END IF;

  -- Idempotent: drop a prior task of the same deterministic name so re-runs are clean.
  SELECT COUNT(*) INTO v_exists FROM dba_advisor_tasks
   WHERE task_name = v_task AND advisor_name = 'SQL Tuning Advisor';
  IF v_exists > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP-CLEANUP: dropping existing advisor task '||v_task||' before re-run.');
    DBMS_SQLTUNE.DROP_TUNING_TASK(v_task);
  END IF;

  -- Create the tuning task for this single sql_id (analysis scope only).
  v_task := DBMS_SQLTUNE.CREATE_TUNING_TASK(
              sql_id      => v_sql_id,
              scope       => DBMS_SQLTUNE.SCOPE_COMPREHENSIVE,
              time_limit  => v_time_limit,
              task_name   => v_task,
              description => 'Auto STA analysis for '||v_sql_id||' (recommendations only; nothing applied)');

  DBMS_OUTPUT.PUT_LINE('OK: created tuning task '||v_task);
  DBMS_SQLTUNE.EXECUTE_TUNING_TASK(task_name => v_task);
  DBMS_OUTPUT.PUT_LINE('OK: executed tuning task '||v_task);
  DBMS_OUTPUT.PUT_LINE('KEYVAL sta_task_name='||v_task);
END;
/

PROMPT
PROMPT === Tuning task report (TEXT) — RECOMMENDATIONS ONLY; NOTHING APPLIED ===
SET HEADING OFF
SET PAGESIZE 0
SELECT DBMS_SQLTUNE.REPORT_TUNING_TASK('STA_'||'&SQL_ID', 'TEXT', 'ALL', 'ALL') AS tuning_report
FROM   dual;

PROMPT
PROMPT === Recommendation inventory for this task (what a HUMAN could later apply via runbook) ===
SET HEADING ON
SET PAGESIZE 200
COLUMN command FORMAT A24
COLUMN benefit FORMAT A12
COLUMN detail  FORMAT A60
SELECT a.command,
       TO_CHAR(r.benefit) AS benefit,
       SUBSTR(NVL(a.attr1, f.message),1,60) AS detail
FROM   dba_advisor_actions a
       LEFT JOIN dba_advisor_recommendations r
         ON r.task_id = a.task_id AND r.rec_id = a.rec_id
       LEFT JOIN dba_advisor_findings f
         ON f.task_id = a.task_id
WHERE  a.task_name = 'STA_'||'&SQL_ID'
ORDER  BY r.benefit DESC NULLS LAST;

PROMPT
PROMPT *** To APPLY any recommendation above (e.g. ACCEPT_SQL_PROFILE / CREATE INDEX) ***
PROMPT *** follow references/runbooks.md#sql-tuning-advisor — that is a TIER-3 action  ***
PROMPT *** requiring an approval token. This script applied NOTHING.                    ***

PROMPT === sql_tuning_advisor_run.sql complete ===
