-- partition_report.sql
-- TIER: T1 | OBSERVE | read-only partitioning inventory (tables, partitions, intervals)
-- Run via SQLcl saved connection dba_ai_conn:  @partition_report.sql
-- No DML/DDL. Runs on Oracle 19c and 23ai, EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Partitioned tables (DBA_PART_TABLES) ===
COLUMN owner            FORMAT A18
COLUMN table_name       FORMAT A30
COLUMN partitioning_type FORMAT A12
COLUMN subpart_type     FORMAT A12
COLUMN part_count       FORMAT 99999990
COLUMN interval         FORMAT A30
SELECT owner,
       table_name,
       partitioning_type,
       subpartitioning_type AS subpart_type,
       partition_count      AS part_count,
       NVL(interval,'-')    AS interval
FROM   dba_part_tables
WHERE  owner NOT IN ('SYS','SYSTEM','SYSAUX')
ORDER  BY owner, table_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Per-partition detail for the largest partitioned tables ===
COLUMN partition_name FORMAT A28
COLUMN high_value     FORMAT A40
COLUMN seg_mb         FORMAT 9999990.0
SELECT p.table_owner AS owner, p.table_name, p.partition_name,
       SUBSTR(p.high_value,1,40) AS high_value,
       ROUND(s.bytes/1048576,1)  AS seg_mb,
       p.num_rows
FROM   dba_tab_partitions p
LEFT JOIN dba_segments s
  ON s.owner=p.table_owner AND s.segment_name=p.table_name AND s.partition_name=p.partition_name
WHERE  p.table_owner NOT IN ('SYS','SYSTEM','SYSAUX')
ORDER  BY s.bytes DESC NULLS LAST
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Local vs global index status on partitioned tables (DBA_PART_INDEXES) ===
COLUMN index_name FORMAT A30
COLUMN locality   FORMAT A10
SELECT owner, index_name, table_name, partitioning_type, locality, status
FROM   dba_part_indexes
WHERE  owner NOT IN ('SYS','SYSTEM','SYSAUX')
ORDER  BY owner, table_name, index_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL partitioned_tables=' || TO_CHAR(COUNT(*))
FROM   dba_part_tables WHERE owner NOT IN ('SYS','SYSTEM','SYSAUX');
SELECT 'KEYVAL interval_partitioned=' || TO_CHAR(COUNT(*))
FROM   dba_part_tables WHERE interval IS NOT NULL AND owner NOT IN ('SYS','SYSTEM','SYSAUX');
SELECT 'KEYVAL unusable_part_indexes=' || TO_CHAR(COUNT(*))
FROM   dba_ind_partitions WHERE status='UNUSABLE';
SET HEADING ON

PROMPT === partition_report.sql complete ===
