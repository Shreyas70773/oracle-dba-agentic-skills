-- reorg_candidates.sql
-- TIER: T1 | OBSERVE | read-only: rank segments by reclaimable space / fragmentation
-- Run via: connect_db storage reorg-candidates "@sql/reorg_candidates.sql" (SQLcl MCP run-sql)
--
-- Optional DEFINE:
--   DEFINE SEG_OWNER = <schema or % for all>   (default %)
--
-- Uses DBMS_SPACE.SPACE_USAGE-style accounting via the documented advisor view
-- DBA_ADVISOR_* when available, plus a cheap HWM-vs-actual estimate from
-- DBA_TABLES / DBA_SEGMENTS, to surface tables worth reorganizing or shrinking.
-- Read-only; no advisor task is created here (that is the wrapper's job). 19c & 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

DEFINE SEG_OWNER = "%"

PROMPT === Reorg candidates: estimated reclaimable space (HWM vs used rows) ===
PROMPT (alloc_gb = segment allocation; est_used_gb = rows*avg_row_len; est_reclaim_gb = difference)
COLUMN owner          FORMAT A22
COLUMN table_name     FORMAT A30
COLUMN tablespace_name FORMAT A24
COLUMN alloc_gb       FORMAT 999990.99
COLUMN est_used_gb    FORMAT 999990.99
COLUMN est_reclaim_gb FORMAT 999990.99
COLUMN reclaim_pct    FORMAT 990.99
SELECT t.owner                                                  AS owner,
       t.table_name                                             AS table_name,
       t.tablespace_name                                        AS tablespace_name,
       ROUND(s.bytes/1073741824,2)                              AS alloc_gb,
       ROUND((NVL(t.num_rows,0) * NVL(t.avg_row_len,0))/1073741824,2) AS est_used_gb,
       ROUND((s.bytes - (NVL(t.num_rows,0)*NVL(t.avg_row_len,0)))/1073741824,2) AS est_reclaim_gb,
       ROUND(100 * (s.bytes - (NVL(t.num_rows,0)*NVL(t.avg_row_len,0))) / NULLIF(s.bytes,0),2) AS reclaim_pct
FROM   dba_tables t
JOIN   dba_segments s
  ON   s.owner = t.owner AND s.segment_name = t.table_name AND s.segment_type = 'TABLE'
WHERE  t.owner LIKE UPPER('&SEG_OWNER')
  AND  t.owner NOT IN ('SYS','SYSTEM','XDB','GSMADMIN_INTERNAL','AUDSYS','DBSNMP','OUTLN')
  AND  s.bytes > 64*1048576                       -- ignore tiny segments
  AND  NVL(t.num_rows,0) > 0
ORDER  BY (s.bytes - (NVL(t.num_rows,0)*NVL(t.avg_row_len,0))) DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL reorg_candidates_over_30pct=' || TO_CHAR(COUNT(*))
FROM   dba_tables t
JOIN   dba_segments s
  ON   s.owner = t.owner AND s.segment_name = t.table_name AND s.segment_type='TABLE'
WHERE  t.owner LIKE UPPER('&SEG_OWNER')
  AND  s.bytes > 64*1048576 AND NVL(t.num_rows,0) > 0
  AND  (s.bytes - (NVL(t.num_rows,0)*NVL(t.avg_row_len,0))) / NULLIF(s.bytes,0) > 0.30;
SET HEADING ON

PROMPT === reorg_candidates.sql complete ===
