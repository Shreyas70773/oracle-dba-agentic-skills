-- asm_status.sql
-- TIER: T1 | OBSERVE | read-only ASM diskgroup / disk / rebalance status
-- Run via: connect_db storage asm-status "@sql/asm_status.sql"  (SQLcl MCP run-sql)
-- NOTE: must be run on a connection that can see V$ASM_* (ASM instance or a DB instance
--       with ASM visibility). On a non-ASM database these views return no rows — that is fine.
--
-- Optional DEFINE:
--   DEFINE DG_NAME = <diskgroup or % for all>   (default %)
--
-- Read-only. Used by asm_disk_manage.{sh,ps1} for precheck (diskgroup MOUNTED, no rebalance
-- in flight) and postcheck (disk count changed, rebalance state). Stable across 19c & 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

DEFINE DG_NAME = "%"

PROMPT === Diskgroups (V$ASM_DISKGROUP) ===
COLUMN name      FORMAT A20
COLUMN state     FORMAT A12
COLUMN type      FORMAT A8
COLUMN total_gb  FORMAT 999990.99
COLUMN free_gb   FORMAT 999990.99
COLUMN usable_gb FORMAT 999990.99
SELECT name, state, type,
       ROUND(total_mb/1024,2)        AS total_gb,
       ROUND(free_mb/1024,2)         AS free_gb,
       ROUND(usable_file_mb/1024,2)  AS usable_gb,
       offline_disks
FROM   v$asm_diskgroup
WHERE  name LIKE UPPER('&DG_NAME')
ORDER  BY name;

PROMPT
PROMPT === Disks (V$ASM_DISK) ===
COLUMN dg          FORMAT A18
COLUMN disk_name   FORMAT A24
COLUMN path        FORMAT A40
COLUMN mode_status FORMAT A10
COLUMN state       FORMAT A12
SELECT g.name                AS dg,
       d.name                AS disk_name,
       d.path                AS path,
       d.mode_status         AS mode_status,
       d.state               AS state,
       ROUND(d.total_mb/1024,2) AS total_gb
FROM   v$asm_disk d
JOIN   v$asm_diskgroup g ON g.group_number = d.group_number
WHERE  g.name LIKE UPPER('&DG_NAME')
ORDER  BY g.name, d.name;

PROMPT
PROMPT === Rebalance operations (V$ASM_OPERATION) — empty if none in flight ===
COLUMN operation FORMAT A8
COLUMN state     FORMAT A8
SELECT g.name AS dg, o.operation, o.state, o.power,
       o.sofar, o.est_work, o.est_minutes
FROM   v$asm_operation o
JOIN   v$asm_diskgroup g ON g.group_number = o.group_number
ORDER  BY g.name;

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL asm_rebalance_active=' || TO_CHAR(COUNT(*))
FROM   v$asm_operation WHERE operation = 'REBAL';
SELECT 'KEYVAL asm_offline_disks=' || NVL(TO_CHAR(SUM(offline_disks)),'0')
FROM   v$asm_diskgroup WHERE name LIKE UPPER('&DG_NAME');
SET HEADING ON

PROMPT === asm_status.sql complete ===
