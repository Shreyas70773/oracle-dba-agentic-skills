-- sqlmon_report.sql
-- TIER: T1 | OBSERVE | read-only Real-Time SQL Monitoring report
-- Run via SQLcl saved connection dba_ai_conn:  @sqlmon_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Uses DBMS_SQLTUNE.REPORT_SQL_MONITOR (reporting only).
--
-- REQUIRES: Oracle Tuning Pack license (Real-Time SQL Monitoring is part of it).
--
-- Purpose: list recently monitored SQL executions (long-running / parallel are
-- auto-monitored) and emit a detailed SQL Monitor report for a chosen execution so
-- a human can see per-line-of-plan time, rows, and IO — the fastest way to spot the
-- actual bottleneck operator in a slow statement.
--
-- Caller DEFINEs (all optional):
--   DEFINE SQL_ID   = <sql_id>     -- target a specific statement (else lists candidates)
--   DEFINE RPT_TYPE = TEXT         -- TEXT | ACTIVE | HTML   (default TEXT)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 250
SET PAGESIZE 0
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET TRIMSPOOL ON
SET VERIFY OFF
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

DEFINE SQL_ID = ""
DEFINE RPT_TYPE = "TEXT"

PROMPT === Recently monitored SQL executions (V$SQL_MONITOR) ===
SET HEADING ON
SET PAGESIZE 200
COLUMN sql_id       FORMAT A16
COLUMN status       FORMAT A12
COLUMN username     FORMAT A16
COLUMN px_dop       FORMAT 9990 HEADING 'DOP'
COLUMN elapsed_s    FORMAT 999,990.9
COLUMN cpu_s        FORMAT 999,990.9
COLUMN buffer_gets  FORMAT 999,999,999,990
COLUMN started      FORMAT A20
COLUMN sql_text     FORMAT A50
SELECT * FROM (
  SELECT sql_id,
         status,
         username,
         px_maxdop                       AS px_dop,
         ROUND(elapsed_time/1e6, 1)       AS elapsed_s,
         ROUND(cpu_time/1e6, 1)           AS cpu_s,
         buffer_gets,
         TO_CHAR(sql_exec_start,'YYYY-MM-DD HH24:MI:SS') AS started,
         SUBSTR(sql_text,1,50)            AS sql_text
  FROM   v$sql_monitor
  WHERE  sql_text IS NOT NULL
  ORDER  BY elapsed_time DESC NULLS LAST
) WHERE ROWNUM <= 30;

PROMPT
PROMPT === Detailed SQL Monitor report ===
PROMPT === (If SQL_ID is blank, reports the single most expensive monitored execution.) ===
SET HEADING OFF
SET PAGESIZE 0

-- When no SQL_ID given, resolve the heaviest monitored sql_id into a bind.
COLUMN auto_sql_id NEW_VALUE AUTO_SQL_ID NOPRINT
SELECT MAX(sql_id) KEEP (DENSE_RANK FIRST ORDER BY elapsed_time DESC NULLS LAST) AS auto_sql_id
FROM   v$sql_monitor
WHERE  sql_text IS NOT NULL;

-- Emit the report. REPORT_SQL_MONITOR returns a CLOB; type=TEXT|ACTIVE|HTML.
SELECT DBMS_SQLTUNE.REPORT_SQL_MONITOR(
         sql_id       => NVL(NULLIF('&SQL_ID',''), '&AUTO_SQL_ID'),
         type         => '&RPT_TYPE',
         report_level => 'ALL'
       ) AS monitor_report
FROM   dual;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL monitored_executions=' || TO_CHAR(COUNT(*)) ||
       ' active_now=' || TO_CHAR(SUM(CASE WHEN status LIKE 'EXECUTING%' THEN 1 ELSE 0 END))
FROM   v$sql_monitor WHERE sql_text IS NOT NULL;
SELECT 'KEYVAL reported_sql_id=' || NVL(NULLIF('&SQL_ID',''), '&AUTO_SQL_ID') FROM dual;

PROMPT === sqlmon_report.sql complete ===
