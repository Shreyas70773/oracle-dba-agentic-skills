-- smartscan_diagnostics.sql
-- TIER: T1 | OBSERVE | read-only Smart Scan / cell offload diagnostics
-- Run via SQLcl saved connection dba_ai_conn:  @smartscan_diagnostics.sql
-- Mechanism: sqlcl-mcp (run-sql). Read-only: no DML/DDL/secrets.
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard).
--
-- Purpose: answer "why am I (not) getting Smart Scan / flash cache benefit?"
-- before any tuning. Surfaces offload efficiency, top offloaded SQL, flash cache
-- hit ratios, and the in-DB knobs (CELL_FLASH_CACHE attributes, direct path).
-- Cell-side flashcache sizing/attributes (cellcli) are host-side; see scripts/.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Offload efficiency since instance startup — V$SYSSTAT ===
COLUMN statname FORMAT A56
COLUMN gb       FORMAT 9999990.99
SELECT name AS statname, ROUND(value / 1073741824, 2) AS gb
FROM   v$sysstat
WHERE  name IN ('cell physical IO bytes eligible for predicate offload',
                'cell physical IO interconnect bytes returned by smart scan',
                'cell physical IO interconnect bytes',
                'physical read total bytes',
                'cell physical IO bytes saved by storage index',
                'cell flash cache read hits')
ORDER  BY name;

PROMPT
PROMPT === Derived Smart Scan efficiency ratios (KEYVAL) ===
SET HEADING OFF
WITH s AS (
  SELECT
    SUM(CASE WHEN name='cell physical IO bytes eligible for predicate offload' THEN value END) AS eligible,
    SUM(CASE WHEN name='cell physical IO interconnect bytes returned by smart scan' THEN value END) AS returned,
    SUM(CASE WHEN name='physical read total bytes' THEN value END) AS phys_read,
    SUM(CASE WHEN name='cell physical IO bytes saved by storage index' THEN value END) AS si_saved
  FROM v$sysstat)
SELECT 'KEYVAL offload_eligible_gb=' || NVL(TO_CHAR(ROUND(eligible/1073741824,2)),'0') FROM s
UNION ALL
SELECT 'KEYVAL smartscan_returned_gb=' || NVL(TO_CHAR(ROUND(returned/1073741824,2)),'0') FROM s
UNION ALL
SELECT 'KEYVAL storage_index_saved_gb=' || NVL(TO_CHAR(ROUND(si_saved/1073741824,2)),'0') FROM s
UNION ALL
-- pct of eligible bytes that did NOT have to cross the interconnect (higher = better offload)
SELECT 'KEYVAL offload_savings_pct=' ||
       NVL(TO_CHAR(ROUND(CASE WHEN eligible > 0
              THEN (1 - (returned / eligible)) * 100 END, 1)), 'NULL')
FROM s;
SET HEADING ON

PROMPT
PROMPT === Top SQL by cell offload eligible bytes (this is what to tune) — V$SQL ===
COLUMN sql_id        FORMAT A14
COLUMN child         FORMAT 99999
COLUMN execs         FORMAT 99999990
COLUMN offload_gb    FORMAT 999990.99
COLUMN returned_gb   FORMAT 999990.99
COLUMN offloaded     FORMAT A10
SELECT sql_id,
       child_number AS child,
       executions   AS execs,
       ROUND(io_cell_offload_eligible_bytes / 1073741824, 2)        AS offload_gb,
       ROUND(io_interconnect_bytes / 1073741824, 2)                 AS returned_gb,
       CASE WHEN io_cell_offload_eligible_bytes > 0 THEN 'YES' ELSE 'no' END AS offloaded
FROM   v$sql
WHERE  io_cell_offload_eligible_bytes > 0
ORDER  BY io_cell_offload_eligible_bytes DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Segments pinned in flash cache (in-DB attribute) — DBA_TABLES / DBA_INDEXES CELL_FLASH_CACHE ===
COLUMN owner            FORMAT A22
COLUMN segment_name     FORMAT A30
COLUMN seg_type         FORMAT A10
COLUMN cell_flash_cache FORMAT A18
SELECT owner, table_name AS segment_name, 'TABLE' AS seg_type, cell_flash_cache
FROM   dba_tables
WHERE  cell_flash_cache IS NOT NULL AND cell_flash_cache <> 'DEFAULT'
UNION ALL
SELECT owner, index_name, 'INDEX', cell_flash_cache
FROM   dba_indexes
WHERE  cell_flash_cache IS NOT NULL AND cell_flash_cache <> 'DEFAULT'
ORDER  BY owner, segment_name
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Things that DISABLE Smart Scan (anti-patterns to check) ===
COLUMN name  FORMAT A34
COLUMN value FORMAT A22
SELECT name, value
FROM   v$parameter
WHERE  name IN ('cell_offload_processing',  -- must be TRUE for offload
                'optimizer_index_cost_adj', -- low values favour index access (no full scan -> no Smart Scan)
                'parallel_degree_policy',
                'parallel_force_local',
                '_serial_direct_read')       -- direct path is a Smart Scan prerequisite
ORDER  BY name;

PROMPT === smartscan_diagnostics.sql complete ===
