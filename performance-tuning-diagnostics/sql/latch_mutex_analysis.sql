-- latch_mutex_analysis.sql
-- TIER: T1 | OBSERVE | read-only latch & mutex contention analysis report
-- Run via SQLcl saved connection dba_ai_conn:  @latch_mutex_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Read-only against V$/GV$ dynamic performance views.
--
-- Purpose: identify latch and library-cache/cursor mutex contention (the classic
-- symptoms of hard-parse storms, no-bind-variable apps, hot blocks, shared pool
-- pressure). Pairs with wait_event_analysis.sql when 'Concurrency' /
-- 'cursor: pin S', 'latch: ...' events dominate.
--
-- Optional DEFINEs:
--   DEFINE TOP_N = 20

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

DEFINE TOP_N = 20

PROMPT === Top latches by sleeps / miss ratio (V$LATCH) ===
COLUMN name           FORMAT A36
COLUMN gets           FORMAT 999,999,999,990
COLUMN misses         FORMAT 999,999,990
COLUMN sleeps         FORMAT 999,999,990
COLUMN miss_pct       FORMAT 990.999
COLUMN sleep_per_miss FORMAT 990.999
COLUMN spin_gets      FORMAT 999,999,990
SELECT * FROM (
  SELECT name,
         gets,
         misses,
         sleeps,
         spin_gets,
         ROUND(100*misses/NULLIF(gets,0), 3)    AS miss_pct,
         ROUND(sleeps/NULLIF(misses,0), 3)      AS sleep_per_miss
  FROM   v$latch
  WHERE  gets > 0
  ORDER  BY sleeps DESC, misses DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Latch contention by child (hot latch identification) (V$LATCH_CHILDREN) ===
COLUMN name      FORMAT A34
COLUMN child#    FORMAT 999990
COLUMN gets      FORMAT 999,999,999,990
COLUMN misses    FORMAT 999,999,990
COLUMN sleeps    FORMAT 999,999,990
SELECT * FROM (
  SELECT name, child#, gets, misses, sleeps
  FROM   v$latch_children
  WHERE  sleeps > 0
  ORDER  BY sleeps DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Library cache / cursor MUTEX sleeps (V$MUTEX_SLEEP) ===
PROMPT === High 'cursor: pin S' / 'Cursor Pin' / 'hash table' => parsing/cursor concurrency ===
COLUMN mutex_type FORMAT A26
COLUMN location   FORMAT A40
COLUMN sleeps     FORMAT 999,999,999,990
COLUMN wait_time  FORMAT 999,999,999,990
SELECT * FROM (
  SELECT mutex_type, location, sleeps, wait_time
  FROM   v$mutex_sleep
  WHERE  sleeps > 0
  ORDER  BY sleeps DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Mutex sleep history by holding/requesting object (V$MUTEX_SLEEP_HISTORY) ===
COLUMN mutex_type      FORMAT A24
COLUMN sleeps          FORMAT 999,999,990
COLUMN blocking_session FORMAT 999990 HEADING 'BLK_SID'
COLUMN object_name     FORMAT A30
SELECT * FROM (
  SELECT mutex_type,
         SUM(sleeps)       AS sleeps,
         blocking_session,
         MAX(p1)           AS sample_p1
  FROM   v$mutex_sleep_history
  GROUP  BY mutex_type, blocking_session
  ORDER  BY sleeps DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Concurrency-class waits right now (the runtime symptom) (V$SESSION) ===
COLUMN sid        FORMAT 999990
COLUMN username   FORMAT A18
COLUMN event      FORMAT A38
COLUMN p1text     FORMAT A14
COLUMN p1         FORMAT 999999999990
COLUMN sql_id     FORMAT A16
SELECT s.sid, s.username, s.event, s.p1text, s.p1, s.sql_id
FROM   v$session s
WHERE  s.status = 'ACTIVE'
  AND  s.wait_class = 'Concurrency'
ORDER  BY s.seconds_in_wait DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Hard parse pressure indicators (V$SYSSTAT) — drives mutex/library latch heat ===
COLUMN statistic FORMAT A36
COLUMN value     FORMAT 999,999,999,999,990
SELECT name AS statistic, value
FROM   v$sysstat
WHERE  name IN ('parse count (total)','parse count (hard)','execute count',
                'session cursor cache hits','parse time cpu','parse time elapsed')
ORDER  BY name;

PROMPT
PROMPT === SQL most often hard-parsed (no-bind / literal SQL suspects) ===
COLUMN sql_id        FORMAT A16
COLUMN parse_calls   FORMAT 999,999,990
COLUMN executions    FORMAT 999,999,990
COLUMN sql_text      FORMAT A70
SELECT * FROM (
  SELECT sql_id, parse_calls, executions, SUBSTR(sql_text,1,70) AS sql_text
  FROM   v$sql
  WHERE  parse_calls > 0
  ORDER  BY parse_calls DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL hard_parse_ratio_pct=' ||
       NVL(TO_CHAR(ROUND(100*
         MAX(DECODE(name,'parse count (hard)',value)) /
         NULLIF(MAX(DECODE(name,'parse count (total)',value)),0), 2)),'0')
FROM   v$sysstat
WHERE  name IN ('parse count (hard)','parse count (total)');
SELECT 'KEYVAL top_latch_by_sleeps="' || name || '" sleeps=' || sleeps
FROM   (SELECT name, sleeps FROM v$latch WHERE gets > 0 ORDER BY sleeps DESC)
WHERE  ROWNUM = 1;
SELECT 'KEYVAL top_mutex_by_sleeps="' || mutex_type || '" sleeps=' || sleeps
FROM   (SELECT mutex_type, sleeps FROM v$mutex_sleep ORDER BY sleeps DESC)
WHERE  ROWNUM = 1;
SET HEADING ON

PROMPT === latch_mutex_analysis.sql complete ===
