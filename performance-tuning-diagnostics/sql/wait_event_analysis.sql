-- wait_event_analysis.sql
-- TIER: T1 | OBSERVE | read-only wait event / time-model analysis report
-- Run via SQLcl saved connection dba_ai_conn:  @wait_event_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Read-only against V$/GV$ dynamic performance views.
--
-- Purpose: surface where the instance is spending its DB time so a human can
-- decide the next tuning move (I/O, concurrency, CPU, commit, etc.). Output is
-- both human-readable tables and KEYVAL lines for downstream metric scraping.
--
-- Caller DEFINEs (the wrapper scripts/perf_diag.* ALWAYS supplies BOTH for the `waits`
-- report — `DEFINE MINUTES=... \n DEFINE TOP_N=... \n @<this file>`):
--   DEFINE TOP_N    = 15       -- rows of top waits to show
--   DEFINE MINUTES  = 60       -- look-back window (minutes) for the ASH sampler
-- For a bare manual @ invocation, set them first or use the seeded fallbacks below.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

-- Seed sane fallbacks ONLY when the caller did not already DEFINE them, so a
-- wrapper-supplied --minutes / --top-n is honoured (an unconditional DEFINE here
-- would clobber the wrapper value). SQLcl substitutes a defined var; the query below
-- only fires its NEW_VALUE default for an unset one.
SET TERMOUT OFF
COLUMN topn_seed    NEW_VALUE TOP_N    NOPRINT
COLUMN minutes_seed NEW_VALUE MINUTES  NOPRINT
SELECT NVL('&&TOP_N','15')   AS topn_seed,
       NVL('&&MINUTES','60') AS minutes_seed
FROM   dual;
SET TERMOUT ON

PROMPT === Instance + role context (V$INSTANCE / V$DATABASE) ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A30
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A14
SELECT i.instance_name, i.host_name, d.database_role, d.open_mode,
       i.version AS version
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Top time-model components (V$SYS_TIME_MODEL) — where DB time goes ===
COLUMN stat_name FORMAT A40
COLUMN seconds   FORMAT 999,999,990.9
SELECT stat_name,
       ROUND(value/1e6, 1) AS seconds
FROM   v$sys_time_model
WHERE  stat_name IN ('DB time','DB CPU','sql execute elapsed time',
                     'PL/SQL execution elapsed time','parse time elapsed',
                     'hard parse elapsed time','connection management call elapsed time',
                     'background elapsed time')
ORDER  BY value DESC;

PROMPT
PROMPT === Top foreground waits since startup by total time (V$SYSTEM_EVENT) ===
COLUMN event           FORMAT A42
COLUMN wait_class      FORMAT A14
COLUMN total_waits     FORMAT 999,999,999,990
COLUMN time_waited_s   FORMAT 999,999,990.9
COLUMN avg_ms          FORMAT 999,990.99
SELECT * FROM (
  SELECT e.event,
         e.wait_class,
         e.total_waits,
         ROUND(e.time_waited_micro/1e6, 1)                          AS time_waited_s,
         ROUND(e.time_waited_micro/NULLIF(e.total_waits,0)/1000, 2) AS avg_ms
  FROM   v$system_event e
  WHERE  e.wait_class <> 'Idle'
  ORDER  BY e.time_waited_micro DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === DB time grouped by wait class (V$SYSTEM_WAIT_CLASS) ===
COLUMN wait_class    FORMAT A22
COLUMN total_waits   FORMAT 999,999,999,990
COLUMN time_waited_s FORMAT 999,999,990.9
SELECT wait_class,
       total_waits,
       ROUND(time_waited/100, 1) AS time_waited_s   -- time_waited is in centiseconds
FROM   v$system_wait_class
WHERE  wait_class <> 'Idle'
ORDER  BY time_waited DESC;

PROMPT
PROMPT === Live waiting sessions right now (V$SESSION) — non-idle, active ===
COLUMN sid          FORMAT 999990
COLUMN username     FORMAT A18
COLUMN event        FORMAT A38
COLUMN wait_class   FORMAT A14
COLUMN secs_in_wait FORMAT 999990
COLUMN sql_id       FORMAT A16
SELECT s.sid,
       s.username,
       s.event,
       s.wait_class,
       s.seconds_in_wait AS secs_in_wait,
       s.sql_id
FROM   v$session s
WHERE  s.status = 'ACTIVE'
  AND  s.wait_class <> 'Idle'
  AND  s.type = 'USER'
ORDER  BY s.seconds_in_wait DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Top waits over recent window from ASH (V$ACTIVE_SESSION_HISTORY) ===
PROMPT === NOTE: ASH requires the Diagnostics Pack license. Skip block if not licensed. ===
COLUMN event       FORMAT A42
COLUMN wait_class  FORMAT A16
COLUMN samples     FORMAT 999,999,990
COLUMN pct         FORMAT 990.9
SELECT * FROM (
  SELECT NVL(event,'ON CPU')        AS event,
         NVL(wait_class,'CPU')      AS wait_class,
         COUNT(*)                   AS samples,
         ROUND(100*RATIO_TO_REPORT(COUNT(*)) OVER (), 1) AS pct
  FROM   v$active_session_history
  WHERE  sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(&MINUTES, 'MINUTE')
  GROUP  BY NVL(event,'ON CPU'), NVL(wait_class,'CPU')
  ORDER  BY samples DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Top SQL by ASH samples over window (offenders behind the waits) ===
COLUMN sql_id     FORMAT A16
COLUMN samples    FORMAT 999,999,990
COLUMN top_event  FORMAT A38
-- Per sql_id: total ASH samples in the window + its single most-sampled event.
-- (Aggregate per (sql_id,event), then collapse to one row per sql_id with KEEP/
--  DENSE_RANK FIRST on the per-event sample count — no analytic function nested in
--  an aggregate, which Oracle would reject.)
SELECT sql_id, samples, top_event FROM (
  SELECT sql_id,
         SUM(ev_samples)                                                   AS samples,
         MAX(event) KEEP (DENSE_RANK FIRST ORDER BY ev_samples DESC)       AS top_event
  FROM (
    SELECT sql_id,
           NVL(event,'ON CPU') AS event,
           COUNT(*)            AS ev_samples
    FROM   v$active_session_history
    WHERE  sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(&MINUTES, 'MINUTE')
      AND  sql_id IS NOT NULL
    GROUP  BY sql_id, NVL(event,'ON CPU')
  )
  GROUP  BY sql_id
  ORDER  BY samples DESC
) WHERE ROWNUM <= &TOP_N;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL db_time_seconds=' ||
       NVL(TO_CHAR(ROUND(MAX(DECODE(stat_name,'DB time',value))/1e6,1)),'NULL') ||
       ' db_cpu_seconds=' ||
       NVL(TO_CHAR(ROUND(MAX(DECODE(stat_name,'DB CPU',value))/1e6,1)),'NULL')
FROM   v$sys_time_model;
SELECT 'KEYVAL top_foreground_event="' || event || '" wait_class=' || wait_class ||
       ' time_waited_s=' || ROUND(time_waited_micro/1e6,1)
FROM   (SELECT event, wait_class, time_waited_micro
        FROM   v$system_event
        WHERE  wait_class <> 'Idle'
        ORDER  BY time_waited_micro DESC)
WHERE  ROWNUM = 1;
SET HEADING ON

PROMPT === wait_event_analysis.sql complete ===
