-- spa_status.sql
-- TIER: T1 | OBSERVE | read-only status of SQL Performance Analyzer tasks + STSs
-- Run via SQLcl saved connection dba_ai_conn:  @spa_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. RAT/Tuning Pack required to USE SPA (this listing is metadata only).
--
-- Optional DEFINE: DEFINE SPA_TASK = <task name>  (filter to one task)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE SPA_TASK = ALL
SET TERMOUT ON

PROMPT === SQL Performance Analyzer tasks — DBA_ADVISOR_TASKS ===
COLUMN task_name FORMAT A30
COLUMN status    FORMAT A14
COLUMN created   FORMAT A20
COLUMN last_exec FORMAT A28
SELECT task_name,
       status,
       TO_CHAR(created,'YYYY-MM-DD HH24:MI:SS') AS created,
       last_execution AS last_exec
FROM   dba_advisor_tasks
WHERE  advisor_name = 'SQL Performance Analyzer'
  AND  ('&SPA_TASK' = 'ALL' OR task_name = '&SPA_TASK')
ORDER  BY created DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Trials / executions per task — DBA_ADVISOR_EXECUTIONS ===
COLUMN task_name      FORMAT A28
COLUMN execution_name FORMAT A28
COLUMN status         FORMAT A12
COLUMN exec_start     FORMAT A20
SELECT task_name,
       execution_name,
       status,
       TO_CHAR(execution_start,'YYYY-MM-DD HH24:MI:SS') AS exec_start
FROM   dba_advisor_executions
WHERE  ('&SPA_TASK' = 'ALL' OR task_name = '&SPA_TASK')
ORDER  BY execution_start DESC NULLS LAST
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === SQL Tuning Sets available — DBA_SQLSET ===
COLUMN owner    FORMAT A20
COLUMN name     FORMAT A30
COLUMN statement_count FORMAT 9999990 HEADING 'STMTS'
SELECT owner, name, statement_count
FROM   dba_sqlset
ORDER  BY owner, name
FETCH FIRST 50 ROWS ONLY;

PROMPT === spa_status.sql complete ===
