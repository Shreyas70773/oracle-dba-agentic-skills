-- exadata_health_summary.sql
-- TIER: T1 | OBSERVE | read-only Exadata in-DB health & cell-visibility summary
-- Run via SQLcl saved connection dba_ai_conn:  @exadata_health_summary.sql
-- Mechanism: sqlcl-mcp (run-sql). Complements host-side exachk/AHF (scripts/run_exachk.*).
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines are machine-parseable for alerting.
--
-- Scope: what the DATABASE can see about the Exadata stack without logging into
-- cells (that is host-side cellcli, see scripts/). Cell connectivity, offload
-- eligibility, flash cache visibility, ASM disk-group headroom, predictive
-- failures surfaced to the DB, and Smart Scan readiness flags.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Platform / version (is this actually Exadata?) — V$INSTANCE / V$VERSION ===
COLUMN instance_name FORMAT A18
COLUMN host_name     FORMAT A40
COLUMN version       FORMAT A20
SELECT instance_name, host_name, version, status, database_status
FROM   v$instance;

PROMPT
PROMPT === Cell connectivity as seen by the DB — V$CELL / V$CELL_STATE ===
COLUMN cell_name  FORMAT A34
COLUMN cell_path  FORMAT A34
-- V$CELL exists on Exadata; on non-Exadata it returns no rows (query is still safe).
SELECT cell_name, cell_path
FROM   v$cell
ORDER  BY cell_name;

PROMPT
PROMPT === Cell config/state rollup — V$CELL_STATE (status by cell) ===
COLUMN statistics_type FORMAT A22
SELECT cell_name, statistics_type, COUNT(*) AS metric_rows
FROM   v$cell_state
GROUP  BY cell_name, statistics_type
ORDER  BY cell_name, statistics_type;

PROMPT
PROMPT === Smart Scan / offload readiness — key instance parameters ===
COLUMN name  FORMAT A34
COLUMN value FORMAT A30
SELECT name, value
FROM   v$parameter
WHERE  name IN ('cell_offload_processing',
                'cell_offload_plan_display',
                'cell_offload_compaction',
                '_serial_direct_read',
                'db_block_checksum')
ORDER  BY name;

PROMPT
PROMPT === Cell offload efficiency (since startup) — V$SYSSTAT (Smart Scan I/O saved) ===
COLUMN statname FORMAT A52
COLUMN gb       FORMAT 999990.99
SELECT name AS statname,
       ROUND(value / 1073741824, 2) AS gb
FROM   v$sysstat
WHERE  name IN ('cell physical IO bytes eligible for predicate offload',
                'cell physical IO interconnect bytes returned by smart scan',
                'cell physical IO interconnect bytes',
                'physical read total bytes',
                'cell flash cache read hits')
ORDER  BY name;

PROMPT
PROMPT === ASM disk group headroom (Exadata griddisks back these) — V$ASM_DISKGROUP ===
COLUMN name           FORMAT A20
COLUMN type           FORMAT A8
COLUMN total_gb       FORMAT 9999990.9
COLUMN free_gb        FORMAT 9999990.9
COLUMN pct_used       FORMAT 990.9
COLUMN req_mirror_gb  FORMAT 9999990.9
SELECT name,
       type,
       ROUND(total_mb / 1024, 1)                                   AS total_gb,
       ROUND(free_mb  / 1024, 1)                                   AS free_gb,
       ROUND(DECODE(total_mb, 0, 0, (total_mb - free_mb) / total_mb * 100), 1) AS pct_used,
       ROUND(required_mirror_free_mb / 1024, 1)                    AS req_mirror_gb
FROM   v$asm_diskgroup
ORDER  BY name;

PROMPT
PROMPT === ASM disks with predictive failure / non-NORMAL mode — V$ASM_DISK ===
COLUMN dg          FORMAT A18
COLUMN disk        FORMAT A30
COLUMN mode_status FORMAT A12
COLUMN state       FORMAT A12
SELECT g.name        AS dg,
       d.name        AS disk,
       d.mode_status AS mode_status,
       d.state       AS state
FROM   v$asm_disk d
       JOIN v$asm_diskgroup g ON g.group_number = d.group_number
WHERE  d.mode_status <> 'ONLINE'
   OR  d.state       <> 'NORMAL'
ORDER  BY g.name, d.name;

PROMPT
PROMPT === Active ASM rebalance operations (expansion/scale-out in flight) — V$ASM_OPERATION ===
COLUMN operation FORMAT A10
COLUMN state     FORMAT A10
COLUMN est_min   FORMAT 999990
SELECT group_number, operation, state, power, est_minutes AS est_min
FROM   v$asm_operation
ORDER  BY group_number;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL cell_count=' || TO_CHAR(COUNT(*)) FROM v$cell;
SELECT 'KEYVAL asm_dg_count=' || TO_CHAR(COUNT(*)) FROM v$asm_diskgroup;
SELECT 'KEYVAL asm_dg_max_pct_used=' ||
       NVL(TO_CHAR(ROUND(MAX(DECODE(total_mb,0,0,(total_mb-free_mb)/total_mb*100)),1)),'NULL')
FROM   v$asm_diskgroup;
SELECT 'KEYVAL asm_disks_not_normal=' || TO_CHAR(COUNT(*))
FROM   v$asm_disk WHERE mode_status <> 'ONLINE' OR state <> 'NORMAL';
SELECT 'KEYVAL asm_rebalance_active=' || TO_CHAR(COUNT(*))
FROM   v$asm_operation;
SELECT 'KEYVAL offload_eligible_gb=' ||
       NVL(TO_CHAR(ROUND(value/1073741824,2)),'0')
FROM   v$sysstat WHERE name = 'cell physical IO bytes eligible for predicate offload';
SELECT 'KEYVAL smartscan_returned_gb=' ||
       NVL(TO_CHAR(ROUND(value/1073741824,2)),'0')
FROM   v$sysstat WHERE name = 'cell physical IO interconnect bytes returned by smart scan';
SET HEADING ON

PROMPT === exadata_health_summary.sql complete ===
