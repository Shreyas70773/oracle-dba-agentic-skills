-- awr_report.sql
-- TIER: T1 | OBSERVE | generate an AWR report (read-only; reads the AWR repository)
-- Run via SQLcl saved connection dba_ai_conn:  @awr_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL on application data; calls the read-only AWR report packages.
--
-- LICENSING: AWR/ADDM/ASH require the Diagnostics Pack. This is a read-only T1 report
-- invoked on demand by the operator via SQLcl MCP (no host wrapper); run it only where
-- the Diagnostics Pack is licensed.
--
-- Caller DEFINEs before running:
--   DEFINE BEGIN_SNAP = <begin snap id>   (required)
--   DEFINE END_SNAP   = <end snap id>     (required)
--   DEFINE RPT_FORMAT = TEXT | HTML       (default TEXT)
-- Optional (defaults to THIS instance's current DBID / instance number):
--   DEFINE RPT_DBID   = <dbid>
--   DEFINE RPT_INST   = <instance_number>
--
-- The report text streams to stdout (SQLcl) for the wrapper to capture/spool.
-- To LIST available snapshots first, use awr_snapshots.sql.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 1000
SET PAGESIZE 0
SET TRIMSPOOL ON
SET TRIMOUT ON
SET VERIFY OFF
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Resolve DBID / instance defaults from the current instance unless overridden.
COLUMN cur_dbid NEW_VALUE _cur_dbid NOPRINT
COLUMN cur_inst NEW_VALUE _cur_inst NOPRINT
SELECT (SELECT dbid FROM v$database) AS cur_dbid,
       (SELECT instance_number FROM v$instance) AS cur_inst
FROM dual;

-- Caller-overridable defaults.
SET TERMOUT OFF
DEFINE RPT_FORMAT = TEXT
DEFINE RPT_DBID = &_cur_dbid
DEFINE RPT_INST = &_cur_inst
SET TERMOUT ON

PROMPT === AWR report : dbid=&RPT_DBID inst=&RPT_INST snaps &BEGIN_SNAP..&END_SNAP format=&RPT_FORMAT ===

-- DBMS_WORKLOAD_REPOSITORY.AWR_REPORT_TEXT / AWR_REPORT_HTML return a pipelined
-- CLOB table; selecting OUTPUT streams the report. Identical API on 19c & 23ai.
-- (Pipelined table functions cannot live inside a SQL CASE, so branch on format.)
COLUMN do_html NEW_VALUE _do_html NOPRINT
SELECT CASE WHEN UPPER('&RPT_FORMAT')='HTML' THEN 1 ELSE 0 END AS do_html FROM dual;

-- Exactly one of the two branches emits rows (the other WHERE filters to zero rows),
-- so the chosen format streams and the other is silent. Works on 19c & 23ai.
-- HTML branch:
SELECT output
FROM   TABLE(DBMS_WORKLOAD_REPOSITORY.AWR_REPORT_HTML(&RPT_DBID, &RPT_INST, &BEGIN_SNAP, &END_SNAP))
WHERE  &_do_html = 1;

-- TEXT branch:
SELECT output
FROM   TABLE(DBMS_WORKLOAD_REPOSITORY.AWR_REPORT_TEXT(&RPT_DBID, &RPT_INST, &BEGIN_SNAP, &END_SNAP))
WHERE  &_do_html = 0;

PROMPT === awr_report.sql complete ===
