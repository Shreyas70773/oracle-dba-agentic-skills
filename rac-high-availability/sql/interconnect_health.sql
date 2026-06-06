-- interconnect_health.sql
-- TIER: T1 | OBSERVE | read-only RAC interconnect + Cache Fusion (GCS/GES) health report
-- Run via SQLcl saved connection dba_ai_conn:  @interconnect_health.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (RAC).
-- No DML/DDL. No secrets. This is the IN-DB diagnostic feed for the
-- "Interconnect / Cache Fusion tuning" L3 task; the runbook interprets these numbers.
--
-- KEY THRESHOLDS (rules of thumb — confirm against AWR/baseline, never act blind):
--   * avg gc cr/current block receive time  > 15 ms  => interconnect/contention problem
--   * 'gc blocks lost' climbing               > 0     => dropped packets / NIC / MTU issue
--   * global cache cr/current block congested        => LMS starvation / CPU pressure
--   * private interconnect MUST be a dedicated, low-latency NIC (verify name below)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Interconnect NIC(s) Oracle is actually using — GV$CLUSTER_INTERCONNECTS ===
PROMPT (Confirm this is the DEDICATED private network, not the public/management NIC.)
COLUMN inst_id    FORMAT 9990
COLUMN name       FORMAT A14
COLUMN ip_address FORMAT A24
COLUMN is_public  FORMAT A10
COLUMN source     FORMAT A40
SELECT inst_id, name, ip_address, is_public, source
FROM   gv$cluster_interconnects
ORDER  BY inst_id, name;

PROMPT
PROMPT === Interconnect protocol / transfer rate — GV$CONFIGURED_INTERCONNECTS ===
COLUMN name       FORMAT A14
COLUMN ip_address FORMAT A24
COLUMN is_public  FORMAT A10
SELECT inst_id, name, ip_address, is_public
FROM   gv$configured_interconnects
ORDER  BY inst_id, name;

PROMPT
PROMPT === Cache Fusion block transfer latency — GV$INSTANCE_CACHE_TRANSFER (top types) ===
COLUMN class       FORMAT A14
COLUMN inst_id     FORMAT 9990
COLUMN cr_block    FORMAT 999999990
COLUMN current_block FORMAT 999999990
COLUMN lost        FORMAT 9999990
SELECT inst_id, class, cr_block, current_block, lost
FROM   gv$instance_cache_transfer
WHERE  cr_block + current_block + lost > 0
ORDER  BY inst_id, (cr_block + current_block) DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === GC block receive times + lost blocks — GV$SYSSTAT (the headline numbers) ===
COLUMN inst_id FORMAT 9990
COLUMN name    FORMAT A48
COLUMN value   FORMAT 99999999990
SELECT inst_id, name, value
FROM   gv$sysstat
WHERE  name IN (
        'gc cr block receive time','gc cr blocks received',
        'gc current block receive time','gc current blocks received',
        'gc blocks lost','gc blocks corrupt',
        'gc cr block flush time','gc current block flush time')
ORDER  BY inst_id, name;

PROMPT
PROMPT === Top Global Cache / GES wait events — GV$SYSTEM_EVENT ===
COLUMN event        FORMAT A40
COLUMN total_waits  FORMAT 999999999990
COLUMN time_waited_s FORMAT 99999990.0
COLUMN avg_ms       FORMAT 99990.00
SELECT inst_id,
       event,
       total_waits,
       ROUND(time_waited_micro/1e6, 1)                              AS time_waited_s,
       ROUND(CASE WHEN total_waits > 0
                  THEN (time_waited_micro/1000)/total_waits ELSE 0 END, 2) AS avg_ms
FROM   gv$system_event
WHERE  (event LIKE 'gc %' OR event LIKE 'ges %' OR event LIKE 'gcs %'
        OR event = 'gc cr request' OR event LIKE 'GCS%')
  AND  total_waits > 0
ORDER  BY inst_id, time_waited_micro DESC
FETCH FIRST 40 ROWS ONLY;

PROMPT
PROMPT === GCS/GES current convert + LMS service — GV$GES_STATISTICS (subset) ===
COLUMN inst_id    FORMAT 9990
COLUMN statistic  FORMAT A48
COLUMN value      FORMAT 999999999990
SELECT inst_id, name AS statistic, value
FROM   gv$ges_statistics
WHERE  name IN ('messages sent directly','messages sent indirectly',
                'messages flow controlled','gcs msgs received',
                'ges msgs received')
ORDER  BY inst_id, name;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
-- avg gc cr block receive time in ms across instances (the single most useful number)
SELECT 'KEYVAL avg_gc_cr_recv_ms=' ||
       NVL(TO_CHAR(ROUND(
         10 * SUM(DECODE(name,'gc cr block receive time',value,0)) /
         NULLIF(SUM(DECODE(name,'gc cr blocks received',value,0)),0), 2)), 'NULL')
FROM   gv$sysstat
WHERE  name IN ('gc cr block receive time','gc cr blocks received');
SELECT 'KEYVAL avg_gc_current_recv_ms=' ||
       NVL(TO_CHAR(ROUND(
         10 * SUM(DECODE(name,'gc current block receive time',value,0)) /
         NULLIF(SUM(DECODE(name,'gc current blocks received',value,0)),0), 2)), 'NULL')
FROM   gv$sysstat
WHERE  name IN ('gc current block receive time','gc current blocks received');
SELECT 'KEYVAL gc_blocks_lost_total=' ||
       NVL(TO_CHAR(SUM(value)), '0')
FROM   gv$sysstat WHERE name='gc blocks lost';
SELECT 'KEYVAL interconnect_nics=' || TO_CHAR(COUNT(DISTINCT name))
FROM   gv$cluster_interconnects WHERE is_public='NO';
SET HEADING ON

PROMPT === interconnect_health.sql complete ===
