-- blockers.sql
-- TIER: T1 | OBSERVE | read-only blocking/runaway session finder
-- Run via SQLcl saved connection dba_ai_conn:  @blockers.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Identifies blocking-lock chains and long-running/runaway sessions so
-- an operator can decide whether to kill one (see kill_session.sql, T2). Emits KEYVAL.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Blocking lock chains (final blocker at the head) — V$SESSION ===
COLUMN blocker_sess FORMAT A16
COLUMN blocker_user FORMAT A18
COLUMN waiter_sess  FORMAT A16
COLUMN waiter_user  FORMAT A18
COLUMN event        FORMAT A34 TRUNC
COLUMN secs_wait    FORMAT 9999990
SELECT blk.sid||','||blk.serial#   AS blocker_sess,
       NVL(blk.username,'(bg)')    AS blocker_user,
       w.sid||','||w.serial#       AS waiter_sess,
       NVL(w.username,'(bg)')      AS waiter_user,
       w.event                     AS event,
       w.seconds_in_wait           AS secs_wait
FROM   v$session w
JOIN   v$session blk ON blk.sid = w.blocking_session
WHERE  w.blocking_session IS NOT NULL
ORDER  BY w.seconds_in_wait DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Sessions that are final blockers (block others, not blocked themselves) ===
COLUMN sess        FORMAT A16
COLUMN username    FORMAT A18
COLUMN program     FORMAT A28 TRUNC
COLUMN sql_id      FORMAT A14
COLUMN blocking_n  FORMAT 99990 HEADING 'BLOCKS#'
SELECT blk.sid||','||blk.serial#                          AS sess,
       NVL(blk.username,'(bg)')                           AS username,
       blk.program                                        AS program,
       blk.sql_id                                         AS sql_id,
       (SELECT COUNT(*) FROM v$session w
         WHERE w.blocking_session = blk.sid)              AS blocking_n
FROM   v$session blk
WHERE  blk.sid IN (SELECT blocking_session FROM v$session WHERE blocking_session IS NOT NULL)
  AND  blk.blocking_session IS NULL
ORDER  BY blocking_n DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Long-running / possible runaway ACTIVE sessions (>60s in current call) ===
COLUMN sess        FORMAT A16
COLUMN username    FORMAT A18
COLUMN sql_id      FORMAT A14
COLUMN status      FORMAT A10
COLUMN last_call_s FORMAT 9999990 HEADING 'CALL_SECS'
COLUMN program     FORMAT A28 TRUNC
SELECT s.sid||','||s.serial#   AS sess,
       NVL(s.username,'(bg)')  AS username,
       s.sql_id                AS sql_id,
       s.status                AS status,
       s.last_call_et          AS last_call_s,
       s.program               AS program
FROM   v$session s
WHERE  s.type   = 'USER'
  AND  s.status = 'ACTIVE'
  AND  s.last_call_et > 60
ORDER  BY s.last_call_et DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL blocking_sessions=' ||
       TO_CHAR((SELECT COUNT(DISTINCT blocking_session) FROM v$session WHERE blocking_session IS NOT NULL))
FROM dual;
SELECT 'KEYVAL waiters_blocked=' ||
       TO_CHAR((SELECT COUNT(*) FROM v$session WHERE blocking_session IS NOT NULL))
FROM dual;
SELECT 'KEYVAL longest_block_secs=' ||
       NVL(TO_CHAR((SELECT MAX(seconds_in_wait) FROM v$session WHERE blocking_session IS NOT NULL)),'0')
FROM dual;
SET HEADING ON

PROMPT === blockers.sql complete ===
