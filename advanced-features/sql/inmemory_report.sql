-- inmemory_report.sql
-- TIER: T1 | OBSERVE | read-only Database In-Memory pool + population status
-- Run via SQLcl saved connection dba_ai_conn:  @inmemory_report.sql
-- No DML/DDL. Reports IM column store sizing, populated segments, and per-object attributes.
-- Runs on Oracle 19c and 23ai, EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE

PROMPT === IM column store sizing (parameters) ===
COLUMN name  FORMAT A36
COLUMN value FORMAT A40
SELECT name, value
FROM   v$parameter
WHERE  name IN ('inmemory_size','inmemory_query','inmemory_force',
                'inmemory_clause_default','inmemory_virtual_columns',
                'inmemory_expressions_usage','sga_target','sga_max_size')
ORDER  BY name;

PROMPT
PROMPT === IM area allocation (V$INMEMORY_AREA) ===
COLUMN pool          FORMAT A24
COLUMN alloc_gb      FORMAT 999990.99
COLUMN used_gb       FORMAT 999990.99
SELECT pool,
       ROUND(alloc_bytes/1073741824,2) AS alloc_gb,
       ROUND(used_bytes /1073741824,2) AS used_gb,
       populate_status
FROM   v$inmemory_area;

PROMPT
PROMPT === Populated segments (V$IM_SEGMENTS) ===
COLUMN owner        FORMAT A20
COLUMN segment_name FORMAT A30
COLUMN bytes_mb     FORMAT 9999990.0
COLUMN inmem_mb     FORMAT 9999990.0
SELECT owner, segment_name,
       ROUND(bytes/1048576,1)             AS bytes_mb,
       ROUND(inmemory_size/1048576,1)     AS inmem_mb,
       populate_status, inmemory_compression
FROM   v$im_segments
ORDER  BY inmemory_size DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Objects flagged INMEMORY but not yet populated (DBA_TABLES) ===
COLUMN inmemory_priority FORMAT A10
SELECT owner, table_name, inmemory, inmemory_priority, inmemory_compression
FROM   dba_tables
WHERE  inmemory = 'ENABLED'
ORDER  BY owner, table_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL inmemory_size=' ||
       NVL((SELECT value FROM v$parameter WHERE name='inmemory_size'),'0') FROM dual;
SELECT 'KEYVAL im_segments_populated=' || TO_CHAR(COUNT(*))
FROM   v$im_segments WHERE populate_status='COMPLETED';
SELECT 'KEYVAL tables_flagged_inmemory=' || TO_CHAR(COUNT(*))
FROM   dba_tables WHERE inmemory='ENABLED';
SET HEADING ON

PROMPT === inmemory_report.sql complete ===
