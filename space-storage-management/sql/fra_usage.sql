-- fra_usage.sql
-- TIER: T1 | OBSERVE | read-only Flash Recovery Area (FRA) usage + reclaimable breakdown
-- Run via: connect_db storage fra-usage "@sql/fra_usage.sql"  (SQLcl MCP run-sql, dba_ai_conn)
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard). No DML/DDL. No secrets.
--
-- Safety precheck for FRA reclamation (scripts/fra_reclaim.*). Shows how full the FRA
-- is and how much is RECLAIMABLE (i.e. removable by RMAN within the retention policy)
-- so reclamation never deletes anything still required for recovery / standby apply.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === FRA destination + size (V$RECOVERY_FILE_DEST) ===
COLUMN name             FORMAT A56
COLUMN limit_gb         FORMAT 999990.99
COLUMN used_gb          FORMAT 999990.99
COLUMN reclaimable_gb   FORMAT 999990.99
COLUMN used_pct         FORMAT 9990.99
SELECT SUBSTR(name,1,56)                          AS name,
       ROUND(space_limit/1073741824,2)            AS limit_gb,
       ROUND(space_used/1073741824,2)             AS used_gb,
       ROUND(space_reclaimable/1073741824,2)      AS reclaimable_gb,
       ROUND(space_used/NULLIF(space_limit,0)*100,2) AS used_pct,
       number_of_files                            AS num_files
FROM   v$recovery_file_dest;

PROMPT
PROMPT === FRA usage by file type (V$RECOVERY_AREA_USAGE) ===
COLUMN file_type       FORMAT A26
COLUMN pct_used        FORMAT 9990.99
COLUMN pct_reclaimable FORMAT 9990.99
SELECT file_type                       AS file_type,
       percent_space_used              AS pct_used,
       percent_space_reclaimable       AS pct_reclaimable,
       number_of_files                 AS num_files
FROM   v$recovery_area_usage
ORDER  BY percent_space_used DESC;

PROMPT
PROMPT === Reclaim signals (db_recovery_file_dest_size headroom) ===
COLUMN name  FORMAT A26
COLUMN value FORMAT A40
SELECT name, value FROM v$parameter
WHERE  name IN ('db_recovery_file_dest','db_recovery_file_dest_size')
ORDER  BY name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) — drives reclaim gate ===
SET HEADING OFF
SELECT 'KEYVAL fra_pct_used=' ||
       NVL(TO_CHAR(ROUND(space_used/NULLIF(space_limit,0)*100,2)),'0')
FROM   v$recovery_file_dest;
SELECT 'KEYVAL fra_pct_reclaimable=' ||
       NVL(TO_CHAR(ROUND(SUM(percent_space_reclaimable),2)),'0')
FROM   v$recovery_area_usage;
SELECT 'KEYVAL fra_reclaimable_gb=' ||
       NVL(TO_CHAR(ROUND(space_reclaimable/1073741824,2)),'0')
FROM   v$recovery_file_dest;
SELECT 'KEYVAL fra_used_gb=' ||
       NVL(TO_CHAR(ROUND(space_used/1073741824,2)),'0')
FROM   v$recovery_file_dest;
SET HEADING ON

PROMPT === fra_usage.sql complete ===
