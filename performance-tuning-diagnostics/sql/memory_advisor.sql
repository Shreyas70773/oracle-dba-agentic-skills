-- memory_advisor.sql
-- TIER: T1 | OBSERVE | read-only SGA / PGA sizing advisory report
-- Run via SQLcl saved connection dba_ai_conn:  @memory_advisor.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads the in-memory advisories the instance already maintains.
--
-- Purpose: summarise current memory configuration and the optimizer/buffer/PGA
-- ADVICE views so a human can decide a resize. ACTUAL resize of SGA/PGA parameters
-- is TIER 3 (instance-affecting, may require restart) -> see references/runbooks.md
-- #memory-tuning. This script ONLY observes and recommends.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Current memory parameters (V$PARAMETER) ===
COLUMN name        FORMAT A28
COLUMN value       FORMAT A24
COLUMN isdefault   FORMAT A9
SELECT name, value, isdefault
FROM   v$parameter
WHERE  name IN ('memory_target','memory_max_target',
                'sga_target','sga_max_size',
                'pga_aggregate_target','pga_aggregate_limit',
                'db_cache_size','shared_pool_size','large_pool_size',
                'java_pool_size','streams_pool_size','inmemory_size',
                'use_large_pages','_realfree_heap_pagesize')
ORDER  BY name;

PROMPT
PROMPT === Current SGA component sizes (V$SGAINFO) ===
COLUMN name       FORMAT A34
COLUMN bytes_mb   FORMAT 999,999,990.9
COLUMN resizeable FORMAT A10
SELECT name,
       ROUND(bytes/1048576, 1) AS bytes_mb,
       resizeable
FROM   v$sgainfo
ORDER  BY bytes DESC;

PROMPT
PROMPT === Buffer cache advice (V$DB_CACHE_ADVICE) — relative physical reads vs size ===
PROMPT === size_factor 1.0 = current. Look for the knee where est reads stop dropping. ===
COLUMN size_for_estimate_mb FORMAT 999,999,990 HEADING 'CACHE_MB'
COLUMN size_factor          FORMAT 990.99
COLUMN est_phys_reads       FORMAT 999,999,999,999,990
COLUMN est_phys_read_factor FORMAT 990.99
SELECT size_for_estimate                          AS size_for_estimate_mb,
       size_factor,
       estd_physical_reads                        AS est_phys_reads,
       estd_physical_read_factor                  AS est_phys_read_factor
FROM   v$db_cache_advice
WHERE  name = 'DEFAULT'
  AND  block_size = (SELECT value FROM v$parameter WHERE name='db_block_size')
  AND  advice_status = 'ON'
ORDER  BY size_for_estimate;

PROMPT
PROMPT === PGA target advice (V$PGA_TARGET_ADVICE) — find smallest target with low overalloc ===
COLUMN pga_target_mb     FORMAT 999,999,990 HEADING 'PGA_TGT_MB'
COLUMN pga_target_factor FORMAT 990.99
COLUMN est_pga_cache_hit FORMAT 990.9 HEADING 'CACHE_HIT%'
COLUMN est_overalloc     FORMAT 999,999,990 HEADING 'OVERALLOC_CNT'
SELECT ROUND(pga_target_for_estimate/1048576) AS pga_target_mb,
       pga_target_factor,
       estd_pga_cache_hit_percentage          AS est_pga_cache_hit,
       estd_overalloc_count                   AS est_overalloc
FROM   v$pga_target_advice
ORDER  BY pga_target_for_estimate;

PROMPT
PROMPT === PGA usage now (V$PGASTAT) — overallocation/extra bytes signal undersizing ===
COLUMN name     FORMAT A40
COLUMN value_mb FORMAT 999,999,990.9
COLUMN unit     FORMAT A10
SELECT name,
       CASE WHEN unit = 'bytes' THEN ROUND(value/1048576,1) ELSE value END AS value_mb,
       unit
FROM   v$pgastat
WHERE  name IN ('aggregate PGA target parameter','aggregate PGA auto target',
                'total PGA inuse','total PGA allocated','maximum PGA allocated',
                'over allocation count','extra bytes read/written',
                'cache hit percentage','PGA memory freed back to OS');

PROMPT
PROMPT === Shared pool / library cache health (V$SHARED_POOL_ADVICE + V$LIBRARYCACHE) ===
COLUMN shared_pool_size_mb FORMAT 999,999,990 HEADING 'SP_MB'
COLUMN size_factor         FORMAT 990.99
COLUMN est_lc_time_saved_s FORMAT 999,999,999,990
SELECT shared_pool_size_for_estimate AS shared_pool_size_mb,
       shared_pool_size_factor       AS size_factor,
       estd_lc_time_saved            AS est_lc_time_saved_s
FROM   v$shared_pool_advice
ORDER  BY shared_pool_size_for_estimate;

PROMPT
PROMPT === Key cache-effectiveness ratios (context only; never tune to a ratio alone) ===
COLUMN metric FORMAT A40
COLUMN pct    FORMAT 990.99
SELECT 'buffer cache hit ratio' AS metric,
       ROUND(100*(1 - (SELECT value FROM v$sysstat WHERE name='physical reads cache') /
              NULLIF((SELECT value FROM v$sysstat WHERE name='db block gets from cache') +
                     (SELECT value FROM v$sysstat WHERE name='consistent gets from cache'),0)), 2) AS pct
FROM dual;

PROMPT
PROMPT === Memory resize operations history (V$MEMORY_RESIZE_OPS) — auto-tuning churn ===
COLUMN component   FORMAT A26
COLUMN oper_type   FORMAT A14
COLUMN target_mb   FORMAT 999,999,990
COLUMN start_time  FORMAT A20
SELECT component, oper_type,
       ROUND(target_size/1048576) AS target_mb,
       TO_CHAR(start_time,'YYYY-MM-DD HH24:MI') AS start_time
FROM   v$memory_resize_ops
WHERE  start_time > SYSDATE - 7
ORDER  BY start_time DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL pga_overalloc_count=' ||
       NVL(TO_CHAR(MAX(DECODE(name,'over allocation count',value))),'0') ||
       ' pga_cache_hit_pct=' ||
       NVL(TO_CHAR(MAX(DECODE(name,'cache hit percentage',value))),'NULL')
FROM   v$pgastat;
SELECT 'KEYVAL sga_total_mb=' || ROUND(SUM(bytes)/1048576,1)
FROM   v$sgainfo
WHERE  name NOT IN ('Free SGA Memory Available','Maximum SGA Size');
SET HEADING ON

PROMPT === memory_advisor.sql complete ===
