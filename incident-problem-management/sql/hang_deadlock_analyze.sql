-- hang_deadlock_analyze.sql
-- TIER: T1 | OBSERVE | read-only hang / blocking-tree / deadlock analysis
-- Run via SQLcl saved connection dba_ai_conn:  @hang_deadlock_analyze.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Read-only. This script DESCRIBES the hang; it never kills
-- a session and never takes a systemstate/hanganalyze dump (those are operator-driven
-- via the runbook). Emits KEYVAL lines so the wrapper can decide escalation.
--
-- NOTE: killing a blocker (ALTER SYSTEM KILL SESSION) and oradebug hanganalyze /
-- systemstate dumps are NOT done here — see references/runbooks.md#hang-deadlock.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Blocking tree (root blockers first) — V$SESSION / CONNECT BY ===
COLUMN tree           FORMAT A40
COLUMN sid_serial     FORMAT A14
COLUMN username       FORMAT A16
COLUMN event          FORMAT A32
COLUMN secs_in_wait   FORMAT 99999990
COLUMN sql_id         FORMAT A16
SELECT LPAD(' ', 2 * (LEVEL - 1)) || 'SID ' || s.sid                AS tree,
       s.sid || ',' || s.serial#                                   AS sid_serial,
       s.username,
       SUBSTR(s.event, 1, 32)                                      AS event,
       s.seconds_in_wait                                           AS secs_in_wait,
       s.sql_id
FROM   v$session s
START  WITH s.blocking_session IS NULL
       AND  s.sid IN (SELECT blocking_session FROM v$session WHERE blocking_session IS NOT NULL)
CONNECT BY PRIOR s.sid = s.blocking_session
ORDER  SIBLINGS BY s.seconds_in_wait DESC;

PROMPT
PROMPT === Lock waits with the held/requested object — V$LOCK / DBA_OBJECTS ===
COLUMN holder   FORMAT A10
COLUMN waiter   FORMAT A10
COLUMN lock_type FORMAT A8
COLUMN object_name FORMAT A30
COLUMN mode_held FORMAT A10
COLUMN mode_req  FORMAT A10
SELECT  h.sid                                 AS holder,
        w.sid                                 AS waiter,
        h.type                                AS lock_type,
        o.object_name,
        DECODE(h.lmode,0,'None',1,'Null',2,'RowShare',3,'RowExcl',4,'Share',5,'SShRowX',6,'Exclusive') AS mode_held,
        DECODE(w.request,0,'None',1,'Null',2,'RowShare',3,'RowExcl',4,'Share',5,'SShRowX',6,'Exclusive') AS mode_req
FROM    v$lock h
JOIN    v$lock w  ON h.id1 = w.id1 AND h.id2 = w.id2 AND h.type = w.type
LEFT    JOIN dba_objects o ON o.object_id = h.id1
WHERE   h.lmode > 0
  AND   w.request > 0
  AND   h.sid <> w.sid
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Recent deadlocks recorded in the alert log — V$DIAG_ALERT_EXT (ORA-00060) ===
COLUMN originating_timestamp FORMAT A22
COLUMN message_text          FORMAT A150
SELECT TO_CHAR(CAST(originating_timestamp AS DATE), 'YYYY-MM-DD HH24:MI') AS originating_timestamp,
       SUBSTR(message_text, 1, 150)                                      AS message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '7' DAY
  AND  message_text LIKE '%ORA-00060%'
ORDER  BY originating_timestamp DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Sessions on internal/library/latch waits (possible hang) — V$SESSION ===
COLUMN sid          FORMAT 999990
COLUMN event        FORMAT A40
COLUMN p1text       FORMAT A18
COLUMN secs_in_wait FORMAT 99999990
SELECT sid,
       SUBSTR(event, 1, 40)  AS event,
       p1text,
       seconds_in_wait       AS secs_in_wait
FROM   v$session
WHERE  state = 'WAITING'
  AND  wait_class IN ('Concurrency','Application','Other')
  AND  seconds_in_wait > 30
ORDER  BY seconds_in_wait DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Hang/deadlock summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL blocked_sessions=' || TO_CHAR(COUNT(*))
FROM   v$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL root_blockers=' || TO_CHAR(COUNT(*))
FROM   v$session
WHERE  blocking_session IS NULL
  AND  sid IN (SELECT blocking_session FROM v$session WHERE blocking_session IS NOT NULL);
SELECT 'KEYVAL longest_block_secs=' || NVL(TO_CHAR(MAX(seconds_in_wait)), '0')
FROM   v$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL deadlocks_7d=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '7' DAY
  AND  message_text LIKE '%ORA-00060%';
-- Hang hint: a root blocker that is ITSELF idle/inactive while others wait long => likely hang.
SELECT 'KEYVAL hang_suspected=' ||
       CASE WHEN EXISTS (
              SELECT 1 FROM v$session b
              WHERE b.sid IN (SELECT blocking_session FROM v$session WHERE blocking_session IS NOT NULL)
                AND b.status = 'INACTIVE'
                AND b.last_call_et > 120 )
            THEN 'true' ELSE 'false' END
FROM dual;
SET HEADING ON

PROMPT === hang_deadlock_analyze.sql complete ===
