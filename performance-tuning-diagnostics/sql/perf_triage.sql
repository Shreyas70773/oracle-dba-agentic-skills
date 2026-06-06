-- perf_triage.sql
-- TIER: T1 | OBSERVE | read-only performance "first response" triage snapshot
-- Run via SQLcl saved connection dba_ai_conn:  @perf_triage.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for the wrapper to turn into metrics.
--
-- Purpose: the FIRST thing to look at when "the database is slow". Surfaces the
-- live picture without changing anything: instance state, active session load,
-- top waits right now, top SQL by elapsed/CPU in the cursor cache, blocking-lock
-- chains, and tablespace/temp/undo pressure. This is L1 first-response — it tells
-- you WHERE to look next (AWR/ASH/ADDM, kill a blocker, tune a SQL), it does not act.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';

PROMPT === Instance / DB role & status (V$INSTANCE / V$DATABASE) ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A30
COLUMN status        FORMAT A12
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A20
SELECT i.instance_name, i.host_name, i.status, i.startup_time,
       d.database_role, d.open_mode
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Active session count by status / wait class (V$SESSION) ===
COLUMN status      FORMAT A10
COLUMN wait_class  FORMAT A18
COLUMN sessions    FORMAT 999990
SELECT NVL(s.status,'UNKNOWN')        AS status,
       NVL(s.wait_class,'(none)')     AS wait_class,
       COUNT(*)                       AS sessions
FROM   v$session s
WHERE  s.type = 'USER'
GROUP  BY s.status, s.wait_class
ORDER  BY sessions DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Top current waits among ACTIVE sessions (V$SESSION) ===
COLUMN event      FORMAT A45
COLUMN wait_class FORMAT A18
COLUMN waiters    FORMAT 999990
SELECT NVL(event,'(on CPU / no wait)') AS event,
       NVL(wait_class,'(none)')        AS wait_class,
       COUNT(*)                        AS waiters
FROM   v$session
WHERE  status = 'ACTIVE'
  AND  type   = 'USER'
GROUP  BY event, wait_class
ORDER  BY waiters DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Blocking lock chains right now (V$SESSION blocker -> waiter) ===
COLUMN blocker FORMAT A22
COLUMN waiter  FORMAT A22
COLUMN event   FORMAT A40
SELECT blk.sid||','||blk.serial#                AS blocker,
       w.sid||','||w.serial#                    AS waiter,
       w.event                                  AS event,
       w.seconds_in_wait                        AS secs_wait
FROM   v$session w
JOIN   v$session blk ON blk.sid = w.blocking_session
WHERE  w.blocking_session IS NOT NULL
ORDER  BY w.seconds_in_wait DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Top SQL by elapsed time in cursor cache (V$SQL) — recent heavy hitters ===
COLUMN sql_id        FORMAT A14
COLUMN elapsed_s     FORMAT 999990.99
COLUMN cpu_s         FORMAT 999990.99
COLUMN execs         FORMAT 99999990
COLUMN elapsed_per_exec_s FORMAT 99990.999
COLUMN sql_text      FORMAT A70 TRUNC
SELECT sql_id,
       ROUND(elapsed_time/1e6,2)                          AS elapsed_s,
       ROUND(cpu_time/1e6,2)                              AS cpu_s,
       executions                                         AS execs,
       ROUND((elapsed_time/1e6)/GREATEST(executions,1),3) AS elapsed_per_exec_s,
       SUBSTR(sql_text,1,70)                              AS sql_text
FROM   v$sql
WHERE  elapsed_time > 0
ORDER  BY elapsed_time DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Tablespace usage (% used) — DBA_TABLESPACE_USAGE_METRICS (19c & 23ai) ===
COLUMN tablespace_name FORMAT A30
COLUMN pct_used        FORMAT 9990.99
SELECT tablespace_name,
       ROUND(used_percent,2) AS pct_used
FROM   dba_tablespace_usage_metrics
ORDER  BY used_percent DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL active_user_sessions=' ||
       TO_CHAR((SELECT COUNT(*) FROM v$session WHERE status='ACTIVE' AND type='USER'))
FROM dual;
SELECT 'KEYVAL blocked_sessions=' ||
       TO_CHAR((SELECT COUNT(*) FROM v$session WHERE blocking_session IS NOT NULL))
FROM dual;
SELECT 'KEYVAL longest_block_secs=' ||
       NVL(TO_CHAR((SELECT MAX(seconds_in_wait) FROM v$session WHERE blocking_session IS NOT NULL)),'0')
FROM dual;
SELECT 'KEYVAL max_tbs_pct_used=' ||
       NVL(TO_CHAR(ROUND((SELECT MAX(used_percent) FROM dba_tablespace_usage_metrics),2)),'0')
FROM dual;
SELECT 'KEYVAL host_cpu_busy_pct=' ||
       NVL(TO_CHAR(ROUND((SELECT value FROM v$sysmetric
                          WHERE metric_name='Host CPU Utilization (%)'
                            AND group_id=2 AND rownum=1),2)),'NULL')
FROM dual;
SET HEADING ON

PROMPT === perf_triage.sql complete ===
