-- ash_report.sql
-- TIER: T1 | OBSERVE | generate an ASH report for a time window (read-only)
-- Run via SQLcl saved connection dba_ai_conn:  @ash_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Reads ASH from DBA_HIST_ACTIVE_SESS_HISTORY / V$ACTIVE_SESSION_HISTORY.
-- Diagnostics Pack required; read-only T1 report invoked on demand by the operator
-- via SQLcl MCP (no host wrapper).
--
-- Caller DEFINEs before running:
--   DEFINE ASH_MINUTES = <minutes back from now>   (default 15)
--   DEFINE RPT_FORMAT  = TEXT | HTML               (default TEXT)
-- Optional override of the window end (default = now):
--   leave default; the report covers [now - ASH_MINUTES, now].
--
-- The report streams to stdout (SQLcl) for the wrapper to capture/spool.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 1000
SET PAGESIZE 0
SET TRIMSPOOL ON
SET VERIFY OFF
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

SET TERMOUT OFF
DEFINE ASH_MINUTES = 15
DEFINE RPT_FORMAT = TEXT
SET TERMOUT ON

-- Resolve DBID / instance for the report call.
COLUMN cur_dbid NEW_VALUE _cur_dbid NOPRINT
COLUMN cur_inst NEW_VALUE _cur_inst NOPRINT
SELECT (SELECT dbid FROM v$database) AS cur_dbid,
       (SELECT instance_number FROM v$instance) AS cur_inst
FROM dual;

COLUMN do_html NEW_VALUE _do_html NOPRINT
SELECT CASE WHEN UPPER('&RPT_FORMAT')='HTML' THEN 1 ELSE 0 END AS do_html FROM dual;

PROMPT === ASH report : last &ASH_MINUTES minute(s), dbid=&_cur_dbid inst=&_cur_inst format=&RPT_FORMAT ===

-- DBMS_WORKLOAD_REPOSITORY.ASH_REPORT_TEXT / ASH_REPORT_HTML take begin/end as
-- DATE. Window = [SYSDATE - ASH_MINUTES/1440, SYSDATE]. Same API on 19c & 23ai.
-- Exactly one branch emits rows (the other WHERE filters to zero).
-- HTML branch:
SELECT output
FROM   TABLE(DBMS_WORKLOAD_REPOSITORY.ASH_REPORT_HTML(
              l_dbid        => &_cur_dbid,
              l_inst_num    => &_cur_inst,
              l_btime       => SYSDATE - (&ASH_MINUTES/1440),
              l_etime       => SYSDATE))
WHERE  &_do_html = 1;

-- TEXT branch:
SELECT output
FROM   TABLE(DBMS_WORKLOAD_REPOSITORY.ASH_REPORT_TEXT(
              l_dbid        => &_cur_dbid,
              l_inst_num    => &_cur_inst,
              l_btime       => SYSDATE - (&ASH_MINUTES/1440),
              l_etime       => SYSDATE))
WHERE  &_do_html = 0;

PROMPT === ash_report.sql complete ===
