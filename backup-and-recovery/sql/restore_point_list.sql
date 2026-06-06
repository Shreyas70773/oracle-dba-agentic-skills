-- TIER: T1 | OBSERVE | list all restore points (read-only)
-- Run via: connect_db backup rp-list "@sql/restore_point_list.sql"
--
-- Lists every restore point with whether it GUARANTEES flashback, its SCN,
-- creation time, and storage consumed. Changes nothing.
-- Stable across 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 1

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

PROMPT === end of restore point list ===
