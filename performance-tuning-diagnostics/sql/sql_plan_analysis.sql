-- sql_plan_analysis.sql
-- TIER: T1 | OBSERVE | read-only execution-plan deep-dive for ONE sql_id
-- Run via SQLcl saved connection dba_ai_conn:  @sql_plan_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. The diagnostic backbone of the L3 SQL-tuning runbook: it pulls the
-- real runtime plan (with A-Rows vs E-Rows when statistics_level allows), all child
-- cursors, plan-history across child numbers, bind values, and the SQL text — so a
-- DBA can reason about the actual plan rather than a guessed EXPLAIN PLAN.
--
-- Caller DEFINEs before running:
--   DEFINE SQLID   = <sql_id>            (required)
--   DEFINE CHILDNO = <child number|ALL>  (default ALL)
--
-- Notes:
--   * DBMS_XPLAN.DISPLAY_CURSOR(... 'ALLSTATS LAST') shows A-Rows/E-Rows/A-Time when
--     the cursor was run with STATISTICS_LEVEL=ALL or the /*+ GATHER_PLAN_STATISTICS */
--     hint. Otherwise estimate-only columns appear (still useful).
--   * Identical DBMS_XPLAN API on 19c & 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 5000
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET TRIMSPOOL ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE CHILDNO = ALL
SET TERMOUT ON

PROMPT === SQL text (V$SQL) for sql_id=&SQLID ===
COLUMN sql_fulltext FORMAT A180 WORD_WRAPPED
SELECT sql_fulltext
FROM   v$sql
WHERE  sql_id = '&SQLID'
FETCH FIRST 1 ROWS ONLY;

PROMPT
PROMPT === Child cursors & per-child stats (V$SQL) ===
COLUMN child_number FORMAT 990 HEADING 'CHILD'
COLUMN plan_hash_value FORMAT 9999999990 HEADING 'PLAN_HASH'
COLUMN execs FORMAT 99999990
COLUMN elapsed_s FORMAT 999990.99
COLUMN per_exec_s FORMAT 9990.999
COLUMN buf_gets FORMAT 99999999990
COLUMN rows_proc FORMAT 99999999990
SELECT child_number,
       plan_hash_value,
       executions                                          AS execs,
       ROUND(elapsed_time/1e6,2)                           AS elapsed_s,
       ROUND((elapsed_time/1e6)/GREATEST(executions,1),3)  AS per_exec_s,
       buffer_gets                                         AS buf_gets,
       rows_processed                                      AS rows_proc
FROM   v$sql
WHERE  sql_id = '&SQLID'
ORDER  BY child_number;

PROMPT
PROMPT === Runtime execution plan(s) — DBMS_XPLAN.DISPLAY_CURSOR (ALLSTATS LAST) ===
-- child_number => NULL means "all children"; a number restricts to one child.
SELECT plan_table_output
FROM   TABLE(DBMS_XPLAN.DISPLAY_CURSOR(
              sql_id       => '&SQLID',
              cursor_child_no => CASE WHEN UPPER('&CHILDNO')='ALL' THEN NULL
                                      ELSE TO_NUMBER('&CHILDNO') END,
              format       => 'ALLSTATS LAST +OUTLINE +PEEKED_BINDS +NOTE'));

PROMPT
PROMPT === Plan history across snapshots — DBA_HIST_SQLSTAT (per plan_hash_value) ===
COLUMN plan_hash_value FORMAT 9999999990 HEADING 'PLAN_HASH'
COLUMN snaps   FORMAT 99990
COLUMN tot_execs FORMAT 999999990
COLUMN avg_elapsed_s FORMAT 99990.999
COLUMN avg_buf_gets FORMAT 9999999990
SELECT plan_hash_value,
       COUNT(DISTINCT snap_id)                             AS snaps,
       SUM(executions_delta)                               AS tot_execs,
       ROUND(SUM(elapsed_time_delta)/1e6
             /GREATEST(SUM(executions_delta),1),3)         AS avg_elapsed_s,
       ROUND(SUM(buffer_gets_delta)
             /GREATEST(SUM(executions_delta),1))           AS avg_buf_gets
FROM   dba_hist_sqlstat
WHERE  sql_id = '&SQLID'
GROUP  BY plan_hash_value
ORDER  BY avg_elapsed_s DESC;

PROMPT
PROMPT === Captured bind values — V$SQL_BIND_CAPTURE ===
COLUMN name FORMAT A14
COLUMN datatype_string FORMAT A16
COLUMN value_string FORMAT A40 TRUNC
SELECT name, datatype_string, value_string
FROM   v$sql_bind_capture
WHERE  sql_id = '&SQLID'
ORDER  BY child_number, position
FETCH FIRST 50 ROWS ONLY;

PROMPT === sql_plan_analysis.sql complete ===
