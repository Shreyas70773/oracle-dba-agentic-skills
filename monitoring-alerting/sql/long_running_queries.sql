-- long_running_queries.sql
-- TIER: T1 | OBSERVE | read-only long-running query / operation report
-- Run via SQLcl saved connection dba_ai_conn:  @long_running_queries.sql
-- Covers L1 task: "Long-running query monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- Two complementary signals:
--   * V$SESSION_LONGOPS — operations Oracle itself estimates will run a while
--     (full scans, sorts, RMAN, gather stats) with a % complete + time remaining.
--   * Long-active V$SESSION — any session ACTIVE and executing the same statement
--     for longer than a threshold, regardless of LONGOPS instrumentation.
-- Threshold is a bind: &min_secs (default 300s = 5 min).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE min_secs = 300

PROMPT === Active long-running operations — GV$SESSION_LONGOPS (>= &min_secs s elapsed) ===
COLUMN sess         FORMAT A20
COLUMN opname       FORMAT A28
COLUMN target       FORMAT A26
COLUMN pct_done     FORMAT 9990.99
COLUMN elapsed_s    FORMAT 9999990
COLUMN remaining_s  FORMAT 9999990
SELECT inst_id || ':' || sid || ',' || serial#                  AS sess,
       opname                                                   AS opname,
       target                                                   AS target,
       ROUND(sofar / DECODE(totalwork, 0, NULL, totalwork) * 100, 2) AS pct_done,
       elapsed_seconds                                          AS elapsed_s,
       time_remaining                                           AS remaining_s,
       sql_id                                                   AS sql_id
FROM   gv$session_longops
WHERE  elapsed_seconds >= &min_secs
  AND  (totalwork = 0 OR sofar < totalwork)   -- still running
ORDER  BY elapsed_seconds DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Sessions ACTIVE and in the same call >= &min_secs s — GV$SESSION ===
COLUMN sess        FORMAT A20
COLUMN username    FORMAT A20
COLUMN secs_active FORMAT 9999990
COLUMN event       FORMAT A30
COLUMN sql_id      FORMAT A16
SELECT s.inst_id || ':' || s.sid || ',' || s.serial#           AS sess,
       s.username                                               AS username,
       s.last_call_et                                           AS secs_active,
       s.status                                                 AS status,
       s.event                                                  AS event,
       s.sql_id                                                 AS sql_id
FROM   gv$session s
WHERE  s.status = 'ACTIVE'
  AND  s.type   = 'USER'
  AND  s.username IS NOT NULL
  AND  s.last_call_et >= &min_secs
ORDER  BY s.last_call_et DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === SQL text for the longest-running active SQL — GV$SQL ===
COLUMN sql_id   FORMAT A16
COLUMN sql_text FORMAT A120
SELECT sql_id                                                   AS sql_id,
       SUBSTR(sql_text, 1, 120)                                 AS sql_text
FROM   gv$sql
WHERE  sql_id IN (
         SELECT sql_id FROM gv$session
         WHERE status = 'ACTIVE' AND type = 'USER' AND last_call_et >= &min_secs
       )
GROUP  BY sql_id, SUBSTR(sql_text, 1, 120)
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL longops_running=' || TO_CHAR(COUNT(*))
FROM   gv$session_longops
WHERE  elapsed_seconds >= &min_secs AND (totalwork = 0 OR sofar < totalwork);
SELECT 'KEYVAL long_active_sessions=' || TO_CHAR(COUNT(*))
FROM   gv$session
WHERE  status = 'ACTIVE' AND type = 'USER' AND username IS NOT NULL AND last_call_et >= &min_secs;
SELECT 'KEYVAL max_active_secs=' || NVL(TO_CHAR(MAX(last_call_et)), '0')
FROM   gv$session
WHERE  status = 'ACTIVE' AND type = 'USER' AND username IS NOT NULL;
SET HEADING ON

PROMPT === long_running_queries.sql complete ===
