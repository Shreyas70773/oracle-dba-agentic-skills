-- compression_report.sql
-- TIER: T1 | OBSERVE | read-only table/partition compression inventory + advisor input
-- Run via SQLcl saved connection dba_ai_conn:  @compression_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for machine parsing.
--
-- Optional DEFINEs (default to a broad-but-safe scope when not supplied):
--   DEFINE OWNER_FILTER = 'HR'     -- restrict to one schema; default '%' (all app schemas)
-- Usage from a wrapper script:
--   DEFINE OWNER_FILTER=HR
--   @compression_report.sql

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- OWNER_FILTER is a SQL LIKE pattern (default '%' = all app schemas). The wrapper
-- (check_compression.sh / .ps1) ALWAYS passes a DEFINE OWNER_FILTER=... before this
-- @call, so the value is bound by then. When run by hand without it, SQLcl prompts
-- once for OWNER_FILTER (enter % for all) — that is standard, harmless behaviour.
-- (The previous "COLUMN 1 NEW_VALUE 1" defaulting line was invalid SQL*Plus and is removed.)
SET DEFINE ON

PROMPT === Table-level compression (DBA_TABLES) ===
COLUMN owner        FORMAT A20
COLUMN table_name   FORMAT A30
COLUMN compression  FORMAT A12
COLUMN compress_for FORMAT A20
COLUMN num_rows     FORMAT 99999999990
SELECT owner,
       table_name,
       compression,
       compress_for,
       num_rows
FROM   dba_tables
WHERE  owner LIKE UPPER('&OWNER_FILTER')
  AND  owner NOT IN ('SYS','SYSTEM','OUTLN','XDB','DBSNMP','APPQOSSYS','AUDSYS',
                     'GSMADMIN_INTERNAL','ORDDATA','CTXSYS','MDSYS','LBACSYS','WMSYS')
ORDER  BY owner, table_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Partition-level compression (DBA_TAB_PARTITIONS) ===
COLUMN partition_name FORMAT A28
SELECT table_owner   AS owner,
       table_name,
       partition_name,
       compression,
       compress_for
FROM   dba_tab_partitions
WHERE  table_owner LIKE UPPER('&OWNER_FILTER')
  AND  compression IS NOT NULL
ORDER  BY table_owner, table_name, partition_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Largest uncompressed segments (candidates) — DBA_SEGMENTS ===
COLUMN segment_name FORMAT A30
COLUMN seg_mb       FORMAT 9999999990.0
SELECT s.owner,
       s.segment_name,
       s.segment_type,
       ROUND(s.bytes/1048576, 1) AS seg_mb
FROM   dba_segments s
JOIN   dba_tables   t ON t.owner = s.owner AND t.table_name = s.segment_name
WHERE  s.owner LIKE UPPER('&OWNER_FILTER')
  AND  s.segment_type IN ('TABLE','TABLE PARTITION')
  AND  NVL(t.compression,'DISABLED') = 'DISABLED'
  AND  s.owner NOT IN ('SYS','SYSTEM')
ORDER  BY s.bytes DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL compressed_tables=' || TO_CHAR(COUNT(*))
FROM   dba_tables
WHERE  owner LIKE UPPER('&OWNER_FILTER')
  AND  NVL(compression,'DISABLED') = 'ENABLED';
SELECT 'KEYVAL uncompressed_tables=' || TO_CHAR(COUNT(*))
FROM   dba_tables
WHERE  owner LIKE UPPER('&OWNER_FILTER')
  AND  NVL(compression,'DISABLED') = 'DISABLED'
  AND  owner NOT IN ('SYS','SYSTEM');
SET HEADING ON

PROMPT === compression_report.sql complete ===
