-- awr_snapshots.sql
-- TIER: T1 | OBSERVE | list recent AWR snapshots (read-only) to pick begin/end ids
-- Run via SQLcl saved connection dba_ai_conn:  @awr_snapshots.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reading DBA_HIST_* requires the Diagnostics Pack; this is a
-- read-only T1 report invoked on demand by the operator via SQLcl MCP (no host wrapper).
--
-- Optional DEFINE: DEFINE SNAP_DAYS = 2   (how far back to list; default 2 days)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

SET TERMOUT OFF
DEFINE SNAP_DAYS = 2
SET TERMOUT ON

PROMPT === AWR snapshots in the last &SNAP_DAYS day(s) — DBA_HIST_SNAPSHOT ===
COLUMN snap_id     FORMAT 9999990
COLUMN instance_number FORMAT 990 HEADING 'INST'
COLUMN begin_time  FORMAT A20
COLUMN end_time    FORMAT A20
COLUMN startup_time FORMAT A20
SELECT snap_id,
       instance_number,
       TO_CHAR(begin_interval_time,'YYYY-MM-DD HH24:MI:SS') AS begin_time,
       TO_CHAR(end_interval_time,  'YYYY-MM-DD HH24:MI:SS') AS end_time,
       TO_CHAR(startup_time,       'YYYY-MM-DD HH24:MI:SS') AS startup_time
FROM   dba_hist_snapshot
WHERE  end_interval_time > SYSTIMESTAMP - NUMTODSINTERVAL(&SNAP_DAYS,'DAY')
ORDER  BY snap_id DESC, instance_number;

PROMPT
PROMPT === Current AWR snapshot settings — DBA_HIST_WR_CONTROL ===
COLUMN dbid          FORMAT 9999999999
COLUMN snap_interval FORMAT A20
COLUMN retention     FORMAT A20
COLUMN topnsql       FORMAT A12
SELECT dbid,
       snap_interval,
       retention,
       topnsql
FROM   dba_hist_wr_control;

PROMPT === awr_snapshots.sql complete ===
