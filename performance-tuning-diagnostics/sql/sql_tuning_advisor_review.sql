-- sql_tuning_advisor_review.sql
-- TIER: T1 | OBSERVE | read-only review of SQL Tuning Advisor tasks & findings
-- Run via SQLcl saved connection dba_ai_conn:  @sql_tuning_advisor_review.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reports existing advisor tasks / recommendations.
--
-- REQUIRES: Oracle Tuning Pack license (SQL Tuning Advisor is part of it).
--
-- Purpose: review what the SQL Tuning Advisor has already found WITHOUT running a
-- new task and WITHOUT applying anything. Lists tuning tasks, their status, and the
-- recommendation text/report (SQL profiles, indexes, restructuring, stats, plan
-- baselines). APPLYING a recommendation (ACCEPT_SQL_PROFILE / create index) is
-- TIER 3 -> references/runbooks.md#sql-tuning-advisor. This script ONLY reviews.
--
-- Caller DEFINEs (optional):
--   DEFINE TASK_NAME = <task>     -- show full report for one task (else lists all)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 0
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET TRIMSPOOL ON
SET VERIFY OFF
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

DEFINE TASK_NAME = ""

PROMPT === SQL Tuning Advisor tasks (DBA_ADVISOR_TASKS, advisor=SQL Tuning Advisor) ===
SET HEADING ON
SET PAGESIZE 200
COLUMN task_name    FORMAT A36
COLUMN status       FORMAT A12
COLUMN created      FORMAT A20
COLUMN last_execute FORMAT A20
COLUMN description  FORMAT A40
SELECT task_name, status,
       TO_CHAR(created,'YYYY-MM-DD HH24:MI')          AS created,
       TO_CHAR(last_execution_date,'YYYY-MM-DD HH24:MI') AS last_execute,
       SUBSTR(description,1,40)                        AS description
FROM   dba_advisor_tasks
WHERE  advisor_name = 'SQL Tuning Advisor'
ORDER  BY created DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Findings summary across tasks (DBA_ADVISOR_FINDINGS) ===
COLUMN task_name FORMAT A36
COLUMN type      FORMAT A14
COLUMN message   FORMAT A90
SELECT * FROM (
  SELECT task_name, type, SUBSTR(message,1,90) AS message
  FROM   dba_advisor_findings
  WHERE  task_name IN (SELECT task_name FROM dba_advisor_tasks
                       WHERE advisor_name = 'SQL Tuning Advisor')
  ORDER  BY task_name
) WHERE ROWNUM <= 100;

PROMPT
PROMPT === Recommendation actions (DBA_ADVISOR_ACTIONS) — what it suggests doing ===
COLUMN task_name FORMAT A30
COLUMN command   FORMAT A22
COLUMN benefit   FORMAT A12
COLUMN attr1     FORMAT A50
SELECT * FROM (
  SELECT a.task_name, a.command, TO_CHAR(r.benefit) AS benefit, SUBSTR(a.attr1,1,50) AS attr1
  FROM   dba_advisor_actions a
         LEFT JOIN dba_advisor_recommendations r
           ON r.task_id = a.task_id AND r.rec_id = a.rec_id
  WHERE  a.task_name IN (SELECT task_name FROM dba_advisor_tasks
                         WHERE advisor_name = 'SQL Tuning Advisor')
  ORDER  BY r.benefit DESC NULLS LAST
) WHERE ROWNUM <= 100;

PROMPT
PROMPT === Full text report for a chosen task (set DEFINE TASK_NAME to drill in) ===
SET HEADING OFF
SET PAGESIZE 0
SELECT CASE
         WHEN '&TASK_NAME' IS NULL OR '&TASK_NAME' = ''
           THEN '(no TASK_NAME supplied — set DEFINE TASK_NAME=<task> to print its full report)'
         ELSE DBMS_SQLTUNE.REPORT_TUNING_TASK('&TASK_NAME', 'TEXT', 'ALL', 'ALL')
       END AS tuning_report
FROM   dual;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL sta_task_count=' || TO_CHAR(COUNT(*))
FROM   dba_advisor_tasks WHERE advisor_name = 'SQL Tuning Advisor';
SELECT 'KEYVAL sta_profile_recommendations=' || TO_CHAR(COUNT(*))
FROM   dba_advisor_actions
WHERE  command = 'CREATE SQL PROFILE'
  AND  task_name IN (SELECT task_name FROM dba_advisor_tasks WHERE advisor_name='SQL Tuning Advisor');
SET HEADING ON

PROMPT === sql_tuning_advisor_review.sql complete ===
