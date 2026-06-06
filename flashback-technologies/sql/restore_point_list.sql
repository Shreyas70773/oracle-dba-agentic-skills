-- restore_point_list.sql
-- TIER: T1 | OBSERVE | list all restore points + flashback DB log usage (read-only)
-- Run via: connect_db flashback rp-list "@sql/restore_point_list.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. No DML/DDL.
--
-- Lists every restore point (normal and GUARANTEED), whether it guarantees flashback, its
-- SCN, creation time, and storage pinned. Also reports the flashback recovery window so the
-- operator can see how far back FLASHBACK DATABASE could go and how full the FRA is.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT FAILURE

COLUMN name                          FORMAT A35
COLUMN guarantee_flashback_database  FORMAT A6  HEADING 'GUAR'
COLUMN scn                           FORMAT 9999999999999999
COLUMN storage_size                  FORMAT 999,999,999,999 HEADING 'STORAGE_BYTES'
COLUMN time                          FORMAT A30

PROMPT === Restore points (V$RESTORE_POINT) ===
SELECT name,
       guarantee_flashback_database,
       scn,
       storage_size,
       time
FROM   v$restore_point
ORDER  BY scn;

PROMPT
PROMPT === FLASHBACK DATABASE capability & window (V$DATABASE / V$FLASHBACK_DATABASE_LOG) ===
COLUMN flashback_on FORMAT A14 HEADING 'FLASHBACK_ON'
COLUMN log_mode     FORMAT A14
SELECT log_mode, flashback_on FROM v$database;
COLUMN oldest_flashback_time FORMAT A22
COLUMN retention_target      FORMAT 999999 HEADING 'RETN_MIN'
SELECT TO_CHAR(oldest_flashback_time,'YYYY-MM-DD HH24:MI:SS') AS oldest_flashback_time,
       retention_target,
       ROUND(flashback_size/1024/1024) AS flashback_mb
FROM   v$flashback_database_log;

PROMPT
PROMPT === Machine-parseable summary ===
SET HEADING OFF
SELECT 'KEYVAL restore_point_count=' || TO_CHAR(COUNT(*)) FROM v$restore_point;
SELECT 'KEYVAL guaranteed_rp_count=' || TO_CHAR(COUNT(*))
FROM   v$restore_point WHERE guarantee_flashback_database = 'YES';
SELECT 'KEYVAL flashback_on=' || flashback_on FROM v$database;
SET HEADING ON

PROMPT === restore_point_list.sql complete ===
