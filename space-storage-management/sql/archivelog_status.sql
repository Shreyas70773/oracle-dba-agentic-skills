-- archivelog_status.sql
-- TIER: T1 | OBSERVE | read-only archived-redo status: applied / backed-up / deletable
-- Run via: connect_db storage archivelog-status "@sql/archivelog_status.sql"  (SQLcl MCP run-sql, dba_ai_conn)
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard). No DML/DDL. No secrets.
--
-- This is the safety precheck for archivelog cleanup (scripts/archivelog_cleanup.*).
-- It reports how many archived logs are still NEEDED (not yet applied to all standbys
-- and/or not yet backed up) so cleanup only ever targets logs that are SAFE to remove.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Archive log mode + destinations (V$DATABASE / V$ARCHIVE_DEST) ===
COLUMN log_mode FORMAT A12
SELECT log_mode FROM v$database;
PROMPT
COLUMN destination FORMAT A56
COLUMN target      FORMAT A10
COLUMN status      FORMAT A10
SELECT dest_id, status, target, SUBSTR(destination,1,56) AS destination
FROM   v$archive_dest
WHERE  status <> 'INACTIVE'
ORDER  BY dest_id;

PROMPT
PROMPT === Archived log inventory (V$ARCHIVED_LOG, last 7 days) ===
COLUMN cnt FORMAT 9999990
COLUMN gb  FORMAT 999990.99
SELECT applied                                       AS applied,
       backup_count_band                             AS backed_up,
       COUNT(*)                                      AS cnt,
       ROUND(SUM(blocks*block_size)/1073741824,2)    AS gb
FROM ( SELECT applied,
              CASE WHEN backup_count > 0 THEN 'YES' ELSE 'NO' END AS backup_count_band,
              blocks, block_size
       FROM   v$archived_log
       WHERE  first_time > SYSDATE - 7
         AND  name IS NOT NULL )
GROUP BY applied, backup_count_band
ORDER BY applied, backed_up;

PROMPT
PROMPT === Data Guard apply gap on PRIMARY (V$ARCHIVED_LOG not yet applied to a standby) ===
-- On a single instance with no standby this returns 0 (all rows have dest_id local).
COLUMN not_applied FORMAT 9999990
SELECT COUNT(*) AS not_applied
FROM   v$archived_log
WHERE  applied = 'NO'
  AND  standby_dest = 'YES';

PROMPT
PROMPT === KEYVAL summary (machine-parseable) — drives cleanup safety gate ===
SET HEADING OFF
SELECT 'KEYVAL archivelog_mode=' || log_mode FROM v$database;
-- Logs that are NOT safe to delete: not yet applied to a required standby.
SELECT 'KEYVAL arch_not_applied_to_standby=' || TO_CHAR(COUNT(*))
FROM   v$archived_log
WHERE  applied = 'NO' AND standby_dest = 'YES' AND first_time > SYSDATE - 30;
-- Logs that exist on disk but have NEVER been backed up (unsafe to delete unless policy allows).
SELECT 'KEYVAL arch_unbacked_on_disk=' || TO_CHAR(COUNT(*))
FROM   v$archived_log
WHERE  backup_count = 0 AND deleted = 'NO' AND name IS NOT NULL AND standby_dest = 'NO';
-- Total archived logs physically present (deleted='NO') on disk.
SELECT 'KEYVAL arch_on_disk=' || TO_CHAR(COUNT(*))
FROM   v$archived_log
WHERE  deleted = 'NO' AND name IS NOT NULL;
SET HEADING ON

PROMPT === archivelog_status.sql complete ===
