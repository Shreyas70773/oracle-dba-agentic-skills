-- space_overview.sql
-- TIER: T1 | OBSERVE | read-only space & storage health report
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @space_overview.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Machine-parseable KEYVAL lines emitted at the end.
--
-- Used as the shared precheck/observe surface for every space-storage task:
-- tablespace creation, bigfile management, reorg, defrag, shrink, ILM.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Tablespace space usage (DBA_TABLESPACE_USAGE_METRICS + DBA_TABLESPACES) ===
COLUMN tablespace_name FORMAT A30
COLUMN contents        FORMAT A10
COLUMN bigfile         FORMAT A4
COLUMN extent_mgmt     FORMAT A6  HEADING 'EXTMGMT'
COLUMN seg_space_mgmt  FORMAT A6  HEADING 'SEGMGMT'
COLUMN used_pct        FORMAT 990.99
COLUMN used_gb         FORMAT 999990.99
COLUMN alloc_gb        FORMAT 999990.99
SELECT t.tablespace_name                                        AS tablespace_name,
       t.contents                                               AS contents,
       t.bigfile                                                AS bigfile,
       t.extent_management                                      AS extent_mgmt,
       t.segment_space_management                               AS seg_space_mgmt,
       ROUND(m.used_percent, 2)                                 AS used_pct,
       ROUND(m.used_space  * (t.block_size/1073741824), 2)      AS used_gb,
       ROUND(m.tablespace_size * (t.block_size/1073741824), 2)  AS alloc_gb
FROM   dba_tablespace_usage_metrics m
JOIN   dba_tablespaces t ON t.tablespace_name = m.tablespace_name
ORDER  BY m.used_percent DESC;

PROMPT
PROMPT === Datafiles: autoextend headroom (DBA_DATA_FILES) ===
COLUMN file_name      FORMAT A60
COLUMN tablespace_name FORMAT A26
COLUMN autoext        FORMAT A4
COLUMN size_gb        FORMAT 999990.99
COLUMN maxsize_gb     FORMAT 999990.99
SELECT tablespace_name                                          AS tablespace_name,
       file_id                                                  AS file_id,
       SUBSTR(file_name,1,60)                                   AS file_name,
       autoextensible                                           AS autoext,
       ROUND(bytes/1073741824,2)                                AS size_gb,
       ROUND(DECODE(autoextensible,'YES',maxbytes,bytes)/1073741824,2) AS maxsize_gb
FROM   dba_data_files
ORDER  BY tablespace_name, file_id;

PROMPT
PROMPT === Largest segments (DBA_SEGMENTS, top 25) ===
COLUMN owner          FORMAT A22
COLUMN segment_name   FORMAT A32
COLUMN segment_type   FORMAT A14
COLUMN seg_gb         FORMAT 999990.99
SELECT owner                                                    AS owner,
       segment_name                                             AS segment_name,
       segment_type                                             AS segment_type,
       tablespace_name                                          AS tablespace_name,
       ROUND(bytes/1073741824,2)                                AS seg_gb
FROM   dba_segments
ORDER  BY bytes DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === ASM diskgroup usage (V$ASM_DISKGROUP) — empty if no ASM ===
COLUMN name           FORMAT A20
COLUMN state          FORMAT A12
COLUMN type           FORMAT A8
COLUMN total_gb       FORMAT 999990.99
COLUMN free_gb        FORMAT 999990.99
COLUMN usable_gb      FORMAT 999990.99
COLUMN imbalance      FORMAT 990.99
SELECT name                                                     AS name,
       state                                                    AS state,
       type                                                     AS type,
       ROUND(total_mb/1024,2)                                   AS total_gb,
       ROUND(free_mb/1024,2)                                    AS free_gb,
       ROUND(usable_file_mb/1024,2)                             AS usable_gb,
       offline_disks                                            AS offline_disks
FROM   v$asm_diskgroup
ORDER  BY name;

PROMPT
PROMPT === Active ASM rebalance operations (V$ASM_OPERATION) — empty if none ===
COLUMN operation FORMAT A8
COLUMN state     FORMAT A8
SELECT group_number, operation, state, power,
       sofar, est_work, est_minutes
FROM   v$asm_operation
ORDER  BY group_number;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL tablespaces_over_85pct=' || TO_CHAR(COUNT(*))
FROM   dba_tablespace_usage_metrics
WHERE  used_percent >= 85;
SELECT 'KEYVAL max_tablespace_used_pct=' ||
       NVL(TO_CHAR(ROUND(MAX(used_percent),2)),'0')
FROM   dba_tablespace_usage_metrics;
SELECT 'KEYVAL datafiles_no_autoextend=' || TO_CHAR(COUNT(*))
FROM   dba_data_files
WHERE  autoextensible = 'NO';
SELECT 'KEYVAL asm_diskgroups=' || TO_CHAR(COUNT(*)) FROM v$asm_diskgroup;
SELECT 'KEYVAL asm_rebalance_active=' || TO_CHAR(COUNT(*))
FROM   v$asm_operation WHERE operation = 'REBAL';
SET HEADING ON

PROMPT === space_overview.sql complete ===
