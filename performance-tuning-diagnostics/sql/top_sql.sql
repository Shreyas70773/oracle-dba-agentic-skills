-- top_sql.sql
-- TIER: T1 | OBSERVE | read-only "top SQL / resource consumers" report
-- Run via SQLcl saved connection dba_ai_conn:  @top_sql.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets.
--
-- Caller may DEFINE before running (all optional, defaults supplied):
--   DEFINE TOPN   = 20      -- rows per ranking
--   DEFINE ORDERBY = ELAPSED -- one of ELAPSED | CPU | GETS | READS | EXECS
--
-- Surfaces the heaviest SQL from the shared pool (V$SQL / V$SQLSTATS), the top
-- sessions by resource (V$SESS_IO + V$SESSION), and the top wait events since
-- instance start (V$SYSTEM_EVENT). Use this to pick a sql_id to feed into the
-- L3 SQL-tuning runbook, or a session to consider for the kill-session workflow.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Defaults if the caller did not DEFINE them.
COLUMN dummy NOPRINT
SET TERMOUT OFF
DEFINE TOPN = 20
DEFINE ORDERBY = ELAPSED
SET TERMOUT ON

PROMPT === Top SQL by &ORDERBY (V$SQLSTATS, all cached cursors) — top &TOPN ===
COLUMN sql_id        FORMAT A14
COLUMN elapsed_s     FORMAT 9999990.99
COLUMN cpu_s         FORMAT 9999990.99
COLUMN execs         FORMAT 999999990
COLUMN buf_gets      FORMAT 9999999990
COLUMN disk_reads    FORMAT 9999999990
COLUMN rows_proc     FORMAT 9999999990
COLUMN per_exec_s    FORMAT 99990.999
COLUMN sql_text      FORMAT A60 TRUNC
SELECT sql_id,
       ROUND(elapsed_time/1e6,2)                            AS elapsed_s,
       ROUND(cpu_time/1e6,2)                                AS cpu_s,
       executions                                           AS execs,
       buffer_gets                                          AS buf_gets,
       disk_reads                                           AS disk_reads,
       rows_processed                                       AS rows_proc,
       ROUND((elapsed_time/1e6)/GREATEST(executions,1),3)   AS per_exec_s,
       SUBSTR(sql_text,1,60)                                AS sql_text
FROM   v$sqlstats
ORDER  BY CASE '&ORDERBY'
            WHEN 'CPU'   THEN cpu_time
            WHEN 'GETS'  THEN buffer_gets
            WHEN 'READS' THEN disk_reads
            WHEN 'EXECS' THEN executions
            ELSE elapsed_time
          END DESC
FETCH FIRST &TOPN ROWS ONLY;

PROMPT
PROMPT === Top sessions by logical+physical I/O right now (V$SESS_IO + V$SESSION) ===
COLUMN sess        FORMAT A14
COLUMN username    FORMAT A20
COLUMN program     FORMAT A30 TRUNC
COLUMN block_gets  FORMAT 99999999990
COLUMN cons_gets   FORMAT 99999999990
COLUMN phys_reads  FORMAT 99999999990
SELECT s.sid||','||s.serial#   AS sess,
       NVL(s.username,'(bg)')  AS username,
       s.program               AS program,
       io.block_gets           AS block_gets,
       io.consistent_gets      AS cons_gets,
       io.physical_reads       AS phys_reads
FROM   v$session s
JOIN   v$sess_io io ON io.sid = s.sid
WHERE  s.type = 'USER'
ORDER  BY (io.consistent_gets + io.block_gets + io.physical_reads) DESC
FETCH FIRST &TOPN ROWS ONLY;

PROMPT
PROMPT === Top wait events since instance start (V$SYSTEM_EVENT, non-idle) ===
COLUMN event            FORMAT A45
COLUMN wait_class       FORMAT A18
COLUMN total_waits      FORMAT 99999999990
COLUMN time_waited_s    FORMAT 9999990.99
COLUMN avg_wait_ms      FORMAT 99990.999
SELECT event,
       wait_class,
       total_waits,
       ROUND(time_waited_micro/1e6,2)                          AS time_waited_s,
       ROUND(average_wait*10,3)                                AS avg_wait_ms
FROM   v$system_event
WHERE  wait_class <> 'Idle'
ORDER  BY time_waited_micro DESC
FETCH FIRST &TOPN ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL top_sql_id=' ||
       NVL(MAX(sql_id) KEEP (DENSE_RANK FIRST ORDER BY elapsed_time DESC),'NONE')
FROM   v$sqlstats;
SELECT 'KEYVAL top_sql_elapsed_s=' ||
       NVL(TO_CHAR(ROUND(MAX(elapsed_time)/1e6,2)),'0')
FROM   v$sqlstats;
SET HEADING ON

PROMPT === top_sql.sql complete ===
