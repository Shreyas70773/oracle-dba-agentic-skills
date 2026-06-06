-- blocking_locks.sql
-- TIER: T1 | OBSERVE | read-only blocking-lock report
-- Run via SQLcl saved connection dba_ai_conn:  @blocking_locks.sql
-- Covers L1 task: "Blocking lock monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No KILL SESSION (that is a separate, gated action). No secrets.
-- Emits KEYVAL lines for alerting.
--
-- Blocking chains stall application sessions and, if a blocker holds a TX/TM lock
-- for long, can cascade. This report shows the blocker -> waiter relationships,
-- how long the waiter has been blocked, and the SQL involved, so an operator can
-- decide whether to escalate. NOTE: terminating a blocker (ALTER SYSTEM KILL
-- SESSION) is NOT done here — it is a reversible-but-impactful action handled
-- elsewhere / gated; this script only OBSERVES.
-- For RAC, use GV$ equivalents; this single-instance view set is GV$-safe because
-- BLOCKING_SESSION/FINAL_BLOCKING_SESSION are instance-aware in V$SESSION.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 240
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Blocking chains (blocker -> waiter) — V$SESSION ===
COLUMN blocker        FORMAT A22
COLUMN waiter         FORMAT A22
COLUMN waiter_user    FORMAT A18
COLUMN secs_blocked   FORMAT 9999990
COLUMN wait_event     FORMAT A30
SELECT b.sid || ',' || b.serial# || ' (inst ' || b.inst_id || ')'  AS blocker,
       w.sid || ',' || w.serial# || ' (inst ' || w.inst_id || ')'  AS waiter,
       w.username                                               AS waiter_user,
       w.seconds_in_wait                                        AS secs_blocked,
       w.event                                                  AS wait_event,
       w.sql_id                                                 AS waiter_sql_id
FROM   gv$session w
JOIN   gv$session b
       ON b.inst_id = w.blocking_instance
      AND b.sid     = w.blocking_session
WHERE  w.blocking_session IS NOT NULL
ORDER  BY w.seconds_in_wait DESC;

PROMPT
PROMPT === Lock detail for blockers/waiters — GV$LOCK / DBA_OBJECTS ===
COLUMN sess        FORMAT A22
COLUMN lock_type   FORMAT A10
COLUMN mode_held   FORMAT A12
COLUMN mode_req    FORMAT A12
COLUMN object_name FORMAT A30
SELECT l.sid || ',' || s.serial# || ' (inst ' || l.inst_id || ')'  AS sess,
       l.type                                                   AS lock_type,
       DECODE(l.lmode,0,'NONE',1,'NULL',2,'ROW-S',3,'ROW-X',4,'SHARE',5,'S/ROW-X',6,'EXCLUSIVE') AS mode_held,
       DECODE(l.request,0,'NONE',1,'NULL',2,'ROW-S',3,'ROW-X',4,'SHARE',5,'S/ROW-X',6,'EXCLUSIVE') AS mode_req,
       o.object_name                                            AS object_name
FROM   gv$lock l
JOIN   gv$session s ON s.inst_id = l.inst_id AND s.sid = l.sid
LEFT   JOIN dba_objects o ON o.object_id = l.id1 AND l.type = 'TM'
WHERE  (l.block = 1 OR l.request > 0)
ORDER  BY l.block DESC, l.inst_id, l.sid;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL blocked_sessions=' || TO_CHAR(COUNT(*)) FROM gv$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL blocking_sessions=' || TO_CHAR(COUNT(DISTINCT blocking_instance || ':' || blocking_session))
FROM   gv$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL max_block_secs=' || NVL(TO_CHAR(MAX(seconds_in_wait)), '0')
FROM   gv$session WHERE blocking_session IS NOT NULL;
SET HEADING ON

PROMPT === blocking_locks.sql complete ===
