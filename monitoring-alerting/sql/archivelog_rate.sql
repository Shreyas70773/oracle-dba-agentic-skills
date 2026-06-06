-- archivelog_rate.sql
-- TIER: T1 | OBSERVE | read-only archived-redo generation rate report
-- Run via SQLcl saved connection dba_ai_conn:  @archivelog_rate.sql
-- Covers L1 task: "Archive log generation rate monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- Why monitor the rate: a sudden spike in archived-redo volume fills the FRA and
-- the archive destination, can saturate Data Guard transport/network, and signals
-- abnormal DML (runaway batch, reorg, accidental bulk load). We report per-hour
-- volume for the last 24h, today's running total, and a recent (last 1h) rate.
-- Sizes come from V$ARCHIVED_LOG (BLOCKS * BLOCK_SIZE) which counts actual redo.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Archived redo per hour (last 24h) — V$ARCHIVED_LOG ===
COLUMN hour      FORMAT A16
COLUMN logs      FORMAT 9999990
COLUMN gb        FORMAT 999990.99
SELECT TO_CHAR(completion_time, 'YYYY-MM-DD HH24')              AS hour,
       COUNT(*)                                                 AS logs,
       ROUND(SUM(blocks * block_size) / 1073741824, 2)          AS gb
FROM   v$archived_log
WHERE  completion_time > SYSDATE - 1
  AND  dest_id = (SELECT MIN(dest_id) FROM v$archived_log WHERE completion_time > SYSDATE - 1)
GROUP  BY TO_CHAR(completion_time, 'YYYY-MM-DD HH24')
ORDER  BY hour;

PROMPT
PROMPT === Daily archived redo (last 7 days) — V$ARCHIVED_LOG ===
COLUMN day FORMAT A12
COLUMN gb  FORMAT 9999990.99
SELECT TO_CHAR(completion_time, 'YYYY-MM-DD')                   AS day,
       COUNT(*)                                                 AS logs,
       ROUND(SUM(blocks * block_size) / 1073741824, 2)          AS gb
FROM   v$archived_log
WHERE  completion_time > SYSDATE - 7
  AND  dest_id = (SELECT MIN(dest_id) FROM v$archived_log WHERE completion_time > SYSDATE - 7)
GROUP  BY TO_CHAR(completion_time, 'YYYY-MM-DD')
ORDER  BY day;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
-- redo generated in the last 1 hour (GB) — the "rate" alerting hook
SELECT 'KEYVAL arch_gb_last_1h=' ||
       NVL(TO_CHAR(ROUND(SUM(blocks * block_size) / 1073741824, 2)), '0')
FROM   v$archived_log
WHERE  completion_time > SYSDATE - (1/24)
  AND  dest_id = (SELECT MIN(dest_id) FROM v$archived_log);
-- redo generated in the last 24 hours (GB)
SELECT 'KEYVAL arch_gb_last_24h=' ||
       NVL(TO_CHAR(ROUND(SUM(blocks * block_size) / 1073741824, 2)), '0')
FROM   v$archived_log
WHERE  completion_time > SYSDATE - 1
  AND  dest_id = (SELECT MIN(dest_id) FROM v$archived_log WHERE completion_time > SYSDATE - 1);
-- log switches in the last hour (frequent switches => small redo logs / heavy DML)
SELECT 'KEYVAL log_switches_last_1h=' || TO_CHAR(COUNT(*))
FROM   v$log_history
WHERE  first_time > SYSDATE - (1/24);
SET HEADING ON

PROMPT === archivelog_rate.sql complete ===
