-- partition_analysis.sql
-- TIER: T1 | OBSERVE | read-only partitioning strategy analysis report
-- Run via SQLcl saved connection dba_ai_conn:  @partition_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads DBA_PART_TABLES / DBA_TAB_PARTITIONS / DBA_SEGMENTS etc.
--
-- Purpose: inform a partitioning *strategy* decision. For already-partitioned
-- objects: show scheme, key, partition count, per-partition size + row skew, and
-- local/global index alignment. For NON-partitioned objects: flag large heap
-- tables that are partitioning candidates and the columns commonly filtered (from
-- the optimizer's column usage) to suggest a partition key.
-- DESIGNING/CONVERTING a table to partitioned is structural DDL = TIER 3
-- (references/runbooks.md#partitioning-strategy). This script ONLY observes.
--
-- Caller DEFINEs:
--   DEFINE OWNER = <SCHEMA>          (required; UPPER-cased)
--   DEFINE TABLE_NAME = <TABLE|%>    (optional; default '%' = all tables in schema)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 300
SET TRIMSPOOL ON
SET VERIFY OFF
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

-- OWNER and TABLE_NAME are ALWAYS supplied by the wrapper (scripts/perf_diag.* via
-- `DEFINE OWNER=... \n DEFINE TABLE_NAME=... \n @<this file>`), which also validates
-- them as identifiers. Do NOT re-DEFINE them here: an unconditional `DEFINE OWNER="&1"`
-- would clobber the wrapper-supplied value with an unset positional and break the
-- sanctioned path. TABLE_NAME defaults to '%' inside the wrapper when --table is omitted.

PROMPT === Target scope: OWNER=&OWNER  TABLE_NAME=&TABLE_NAME ===

PROMPT
PROMPT === Existing partitioned tables: scheme + key + counts (DBA_PART_TABLES) ===
COLUMN table_name           FORMAT A28
COLUMN partitioning_type    FORMAT A12 HEADING 'PART_TYPE'
COLUMN subpartitioning_type FORMAT A12 HEADING 'SUBPART_TYPE'
COLUMN partition_count      FORMAT 999,990 HEADING 'PARTS'
COLUMN def_subpart_count    FORMAT 99,990 HEADING 'DEF_SUBP'
COLUMN interval             FORMAT A24
SELECT table_name, partitioning_type, subpartitioning_type,
       partition_count, def_subpartition_count AS def_subpart_count,
       SUBSTR(interval,1,24) AS interval
FROM   dba_part_tables
WHERE  owner = UPPER('&OWNER')
  AND  table_name LIKE UPPER('&TABLE_NAME')
ORDER  BY table_name;

PROMPT
PROMPT === Partition KEY columns (DBA_PART_KEY_COLUMNS) ===
COLUMN name        FORMAT A28 HEADING 'TABLE_NAME'
COLUMN column_name FORMAT A26
COLUMN column_position FORMAT 9990 HEADING 'POS'
SELECT name, column_name, column_position
FROM   dba_part_key_columns
WHERE  owner = UPPER('&OWNER')
  AND  name LIKE UPPER('&TABLE_NAME')
  AND  object_type = 'TABLE'
ORDER  BY name, column_position;

PROMPT
PROMPT === Per-partition size + row skew (DBA_TAB_PARTITIONS + DBA_SEGMENTS) ===
PROMPT === Big variance => unbalanced partitions (hot partition / bad key choice). ===
COLUMN table_name     FORMAT A26
COLUMN partition_name FORMAT A24
COLUMN num_rows       FORMAT 999,999,999,990
COLUMN size_mb        FORMAT 999,999,990.9
COLUMN last_analyzed  FORMAT A18
SELECT * FROM (
  SELECT tp.table_name,
         tp.partition_name,
         tp.num_rows,
         ROUND(NVL(s.bytes,0)/1048576, 1) AS size_mb,
         TO_CHAR(tp.last_analyzed,'YYYY-MM-DD HH24:MI') AS last_analyzed
  FROM   dba_tab_partitions tp
         LEFT JOIN dba_segments s
           ON s.owner = tp.table_owner
          AND s.segment_name = tp.table_name
          AND s.partition_name = tp.partition_name
  WHERE  tp.table_owner = UPPER('&OWNER')
    AND  tp.table_name LIKE UPPER('&TABLE_NAME')
  ORDER  BY tp.table_name, s.bytes DESC NULLS LAST
) WHERE ROWNUM <= 80;

PROMPT
PROMPT === Index partitioning alignment (DBA_PART_INDEXES) — LOCAL vs GLOBAL ===
PROMPT === GLOBAL indexes on partitioned tables complicate partition maintenance. ===
COLUMN index_name FORMAT A30
COLUMN table_name FORMAT A26
COLUMN locality   FORMAT A10
COLUMN alignment  FORMAT A14
COLUMN status     FORMAT A10
SELECT index_name, table_name, locality, alignment, status
FROM   dba_part_indexes
WHERE  owner = UPPER('&OWNER')
  AND  table_name LIKE UPPER('&TABLE_NAME')
ORDER  BY table_name, index_name;

PROMPT
PROMPT === NON-partitioned LARGE heap tables = partitioning CANDIDATES ===
PROMPT === Threshold: segment > ~2GB or > 5M rows. Review access pattern before acting. ===
COLUMN table_name FORMAT A30
COLUMN size_mb    FORMAT 999,999,990.9
COLUMN num_rows   FORMAT 999,999,999,990
SELECT * FROM (
  SELECT t.table_name,
         ROUND(SUM(s.bytes)/1048576, 1) AS size_mb,
         MAX(t.num_rows)                AS num_rows
  FROM   dba_tables t
         JOIN dba_segments s
           ON s.owner = t.owner AND s.segment_name = t.table_name
          AND s.segment_type = 'TABLE'
  WHERE  t.owner = UPPER('&OWNER')
    AND  t.table_name LIKE UPPER('&TABLE_NAME')
    AND  t.partitioned = 'NO'
  GROUP  BY t.table_name
  HAVING SUM(s.bytes) > 2*1024*1024*1024 OR MAX(t.num_rows) > 5000000
  ORDER  BY SUM(s.bytes) DESC
) WHERE ROWNUM <= 50;

PROMPT
PROMPT === Suggested partition-key columns: most-used predicate cols (DBA_TAB_COLS + usage) ===
PROMPT === Date/timestamp cols are classic RANGE/INTERVAL keys; high-NDV cols suit HASH. ===
COLUMN table_name  FORMAT A28
COLUMN column_name FORMAT A26
COLUMN data_type   FORMAT A16
COLUMN ndv         FORMAT 999,999,990 HEADING 'NUM_DISTINCT'
SELECT * FROM (
  SELECT c.table_name, c.column_name, c.data_type, c.num_distinct AS ndv
  FROM   dba_tab_columns c
         JOIN dba_tables t
           ON t.owner = c.owner AND t.table_name = c.table_name AND t.partitioned = 'NO'
  WHERE  c.owner = UPPER('&OWNER')
    AND  c.table_name LIKE UPPER('&TABLE_NAME')
    AND  (c.data_type LIKE '%DATE%' OR c.data_type LIKE 'TIMESTAMP%'
          OR c.num_distinct BETWEEN 4 AND 4096)
  ORDER  BY c.table_name,
            CASE WHEN c.data_type LIKE '%DATE%' OR c.data_type LIKE 'TIMESTAMP%' THEN 0 ELSE 1 END,
            c.num_distinct
) WHERE ROWNUM <= 60;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL partitioned_table_count=' || TO_CHAR(COUNT(*))
FROM   dba_part_tables WHERE owner = UPPER('&OWNER') AND table_name LIKE UPPER('&TABLE_NAME');
SELECT 'KEYVAL candidate_large_heap_count=' || TO_CHAR(COUNT(*))
FROM   ( SELECT t.table_name
         FROM   dba_tables t
                JOIN dba_segments s
                  ON s.owner = t.owner AND s.segment_name = t.table_name AND s.segment_type='TABLE'
         WHERE  t.owner = UPPER('&OWNER') AND t.table_name LIKE UPPER('&TABLE_NAME')
           AND  t.partitioned = 'NO'
         GROUP  BY t.table_name
         HAVING SUM(s.bytes) > 2*1024*1024*1024 OR MAX(t.num_rows) > 5000000 );
SET HEADING ON

PROMPT === partition_analysis.sql complete ===
