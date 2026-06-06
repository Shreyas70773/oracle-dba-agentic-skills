-- fra_usage.sql
-- TIER: T1 | OBSERVE | read-only Fast Recovery Area (FRA) usage report
-- Run via SQLcl saved connection dba_ai_conn:  @fra_usage.sql
-- Covers L1 task: "FRA (Fast Recovery Area) usage monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- The FRA is the #1 silent cause of a hung database: when db_recovery_file_dest_size
-- fills and archived redo cannot be written, the instance STALLS (ORA-19809/19815).
-- "reclaimable" space matters: real exhaustion = (used - reclaimable) approaching
-- 100%. We report both raw %used and an effective %used after reclaim.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === FRA destination + size — V$RECOVERY_FILE_DEST ===
COLUMN name           FORMAT A50
COLUMN size_gb        FORMAT 9999990.99
COLUMN used_gb        FORMAT 9999990.99
COLUMN reclaimable_gb FORMAT 9999990.99
COLUMN pct_used       FORMAT 9990.99
COLUMN pct_effective  FORMAT 9990.99
SELECT name                                                     AS name,
       ROUND(space_limit / 1073741824, 2)                       AS size_gb,
       ROUND(space_used  / 1073741824, 2)                       AS used_gb,
       ROUND(space_reclaimable / 1073741824, 2)                 AS reclaimable_gb,
       CASE WHEN space_limit > 0
            THEN ROUND(100 * space_used / space_limit, 2) ELSE 0 END AS pct_used,
       CASE WHEN space_limit > 0
            THEN ROUND(100 * (space_used - space_reclaimable) / space_limit, 2)
            ELSE 0 END                                          AS pct_effective,
       number_of_files                                          AS files
FROM   v$recovery_file_dest;

PROMPT
PROMPT === FRA usage by file type — V$RECOVERY_AREA_USAGE ===
COLUMN file_type             FORMAT A26
COLUMN pct_space_used        FORMAT 9990.99
COLUMN pct_space_reclaimable FORMAT 9990.99
SELECT file_type                                                AS file_type,
       percent_space_used                                       AS pct_space_used,
       percent_space_reclaimable                                AS pct_space_reclaimable,
       number_of_files                                          AS files
FROM   v$recovery_area_usage
ORDER  BY percent_space_used DESC;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL fra_configured=' || CASE WHEN COUNT(*) > 0 AND MAX(space_limit) > 0 THEN '1' ELSE '0' END
FROM   v$recovery_file_dest;
SELECT 'KEYVAL fra_pct_used=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN space_limit > 0 THEN 100*space_used/space_limit ELSE 0 END), 2)), '0')
FROM   v$recovery_file_dest;
SELECT 'KEYVAL fra_pct_effective=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN space_limit > 0
                                  THEN 100*(space_used-space_reclaimable)/space_limit ELSE 0 END), 2)), '0')
FROM   v$recovery_file_dest;
SET HEADING ON

PROMPT === fra_usage.sql complete ===
