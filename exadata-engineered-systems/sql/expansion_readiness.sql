-- expansion_readiness.sql
-- TIER: T1 | OBSERVE | read-only capacity & ASM-rebalance readiness for rack scale-out
-- Run via SQLcl saved connection dba_ai_conn:  @expansion_readiness.sql
-- Mechanism: sqlcl-mcp (run-sql). Read-only: no DML/DDL/secrets.
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard).
--
-- Purpose: BEFORE an Exadata expansion / rack scale-out (the actual griddisk add +
-- ASM rebalance is TIER 3, host-side, runbook references/runbooks.md#expansion),
-- gather the in-DB facts a human needs for the pre-flight: per-disk-group balance,
-- free vs required-mirror-free headroom, any rebalance already running, ASM power
-- limit, and compatibility attributes that gate adding new-generation cells.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === ASM disk groups: capacity, headroom, redundancy — V$ASM_DISKGROUP ===
COLUMN name          FORMAT A18
COLUMN type          FORMAT A8
COLUMN total_gb      FORMAT 99999990.9
COLUMN free_gb       FORMAT 99999990.9
COLUMN usable_gb     FORMAT 99999990.9
COLUMN pct_used      FORMAT 990.9
COLUMN disks         FORMAT 99990
SELECT name,
       type,
       ROUND(total_mb/1024,1)                                              AS total_gb,
       ROUND(free_mb/1024,1)                                               AS free_gb,
       ROUND((free_mb - required_mirror_free_mb)/1024,1)                   AS usable_gb,
       ROUND(DECODE(total_mb,0,0,(total_mb-free_mb)/total_mb*100),1)       AS pct_used,
       (SELECT COUNT(*) FROM v$asm_disk d WHERE d.group_number = g.group_number) AS disks
FROM   v$asm_diskgroup g
ORDER  BY name;

PROMPT
PROMPT === Per-disk-group balance (max vs min disk %used; high skew = rebalance needed) ===
COLUMN dg          FORMAT A18
COLUMN min_pct     FORMAT 990.9
COLUMN max_pct     FORMAT 990.9
COLUMN skew_pct    FORMAT 990.9
COLUMN disk_count  FORMAT 99990
SELECT g.name AS dg,
       ROUND(MIN(DECODE(d.total_mb,0,0,(d.total_mb-d.free_mb)/d.total_mb*100)),1) AS min_pct,
       ROUND(MAX(DECODE(d.total_mb,0,0,(d.total_mb-d.free_mb)/d.total_mb*100)),1) AS max_pct,
       ROUND(MAX(DECODE(d.total_mb,0,0,(d.total_mb-d.free_mb)/d.total_mb*100))
           - MIN(DECODE(d.total_mb,0,0,(d.total_mb-d.free_mb)/d.total_mb*100)),1) AS skew_pct,
       COUNT(*) AS disk_count
FROM   v$asm_disk d
       JOIN v$asm_diskgroup g ON g.group_number = d.group_number
WHERE  d.group_number > 0
GROUP  BY g.name
ORDER  BY g.name;

PROMPT
PROMPT === In-flight rebalance (must be idle before/after expansion) — V$ASM_OPERATION ===
COLUMN operation FORMAT A10
COLUMN state     FORMAT A10
COLUMN est_min   FORMAT 999990
SELECT group_number, operation, state, power, sofar, est_work, est_minutes AS est_min
FROM   v$asm_operation
ORDER  BY group_number;

PROMPT
PROMPT === ASM power limit + relevant attributes (compat gates adding new cells) — V$ASM_ATTRIBUTE ===
COLUMN dg    FORMAT A18
COLUMN attr  FORMAT A34
COLUMN val   FORMAT A28
SELECT g.name AS dg, a.name AS attr, a.value AS val
FROM   v$asm_attribute a
       JOIN v$asm_diskgroup g ON g.group_number = a.group_number
WHERE  a.name IN ('compatible.asm','compatible.rdbms','compatible.advm',
                  'cell.smart_scan_capable','content.type','au_size')
ORDER  BY g.name, a.name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL asm_rebalance_active=' || TO_CHAR(COUNT(*)) FROM v$asm_operation;
SELECT 'KEYVAL asm_dg_min_usable_gb=' ||
       NVL(TO_CHAR(ROUND(MIN((free_mb - required_mirror_free_mb)/1024),1)),'NULL')
FROM   v$asm_diskgroup;
SELECT 'KEYVAL asm_dg_max_pct_used=' ||
       NVL(TO_CHAR(ROUND(MAX(DECODE(total_mb,0,0,(total_mb-free_mb)/total_mb*100)),1)),'NULL')
FROM   v$asm_diskgroup;
SELECT 'KEYVAL asm_power_limit=' || NVL((SELECT value FROM v$parameter WHERE name='asm_power_limit'),'NULL') FROM dual;
SET HEADING ON

PROMPT === expansion_readiness.sql complete ===
