-- baseline_list.sql
-- TIER: T1 | OBSERVE | read-only SQL Plan Baseline inventory
-- Run via SQLcl saved connection dba_ai_conn:  @baseline_list.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Lists SQL plan baselines (DBA_SQL_PLAN_BASELINES) and capture settings.
-- SPM (SQL Plan Management) baselines are an EE feature; no extra pack required.
--
-- Optional DEFINE: DEFINE SPB_SQLHANDLE = <sql_handle>  (filter to one statement)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 200
SET TRIMSPOOL ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE SPB_SQLHANDLE = ALL
SET TERMOUT ON

PROMPT === SQL Plan Baselines — DBA_SQL_PLAN_BASELINES ===
COLUMN sql_handle  FORMAT A30
COLUMN plan_name   FORMAT A30
COLUMN enabled     FORMAT A4 HEADING 'ENA'
COLUMN accepted    FORMAT A4 HEADING 'ACC'
COLUMN fixed       FORMAT A4 HEADING 'FIX'
COLUMN origin      FORMAT A18
COLUMN last_exec   FORMAT A20
SELECT sql_handle,
       plan_name,
       enabled,
       accepted,
       fixed,
       origin,
       TO_CHAR(last_executed,'YYYY-MM-DD HH24:MI:SS') AS last_exec
FROM   dba_sql_plan_baselines
WHERE  ('&SPB_SQLHANDLE' = 'ALL' OR sql_handle = '&SPB_SQLHANDLE')
ORDER  BY sql_handle, accepted DESC, enabled DESC, plan_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === SPM capture / evolve settings — DBMS_SPM.CONFIGURE / parameters ===
COLUMN parameter_name  FORMAT A40
COLUMN parameter_value FORMAT A40
SELECT parameter_name, parameter_value
FROM   dba_sql_management_config
ORDER  BY parameter_name;

PROMPT
PROMPT === Auto plan capture (optimizer_capture_sql_plan_baselines) ===
COLUMN name  FORMAT A40
COLUMN value FORMAT A20
SELECT name, value
FROM   v$parameter
WHERE  name IN ('optimizer_capture_sql_plan_baselines','optimizer_use_sql_plan_baselines')
ORDER  BY name;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL baseline_count=' ||
       TO_CHAR((SELECT COUNT(*) FROM dba_sql_plan_baselines
                 WHERE ('&SPB_SQLHANDLE' = 'ALL' OR sql_handle = '&SPB_SQLHANDLE'))) FROM dual;
SET HEADING ON

PROMPT === baseline_list.sql complete ===
