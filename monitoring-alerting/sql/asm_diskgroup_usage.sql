-- asm_diskgroup_usage.sql
-- TIER: T1 | OBSERVE | read-only ASM disk group space report
-- Run via SQLcl saved connection dba_ai_conn:  @asm_diskgroup_usage.sql
-- Covers L1 task: "ASM disk group space monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- IMPORTANT: ASM views (V$ASM_DISKGROUP / V$ASM_DISK) are populated in the +ASM
-- instance, not a regular DB instance. If dba_ai_conn points at a database (not
-- +ASM), V$ASM_DISKGROUP returns zero rows -> the script reports "no ASM visible"
-- and emits asm_visible=0 (NOT a failure). Point dba_ai_conn (or an ASM-scoped
-- saved connection) at +ASM to get real numbers, OR collect via asmcmd lsdg on the
-- host (see scripts wrapper). USABLE_FILE_MB already accounts for redundancy and
-- the required mirror free space, so it is the number to alert on.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 100
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === ASM disk groups — V$ASM_DISKGROUP (run against +ASM instance) ===
COLUMN name        FORMAT A20
COLUMN type        FORMAT A10
COLUMN state       FORMAT A12
COLUMN total_gb    FORMAT 9999990.99
COLUMN free_gb     FORMAT 9999990.99
COLUMN usable_gb   FORMAT 9999990.99
COLUMN pct_used    FORMAT 9990.99
SELECT name                                                     AS name,
       type                                                     AS type,
       state                                                    AS state,
       ROUND(total_mb / 1024, 2)                                AS total_gb,
       ROUND(free_mb  / 1024, 2)                                AS free_gb,
       ROUND(usable_file_mb / 1024, 2)                          AS usable_gb,
       CASE WHEN total_mb > 0
            THEN ROUND(100 * (total_mb - free_mb) / total_mb, 2)
            ELSE 0 END                                          AS pct_used,
       offline_disks                                            AS offline_disks
FROM   v$asm_diskgroup
ORDER  BY pct_used DESC;

PROMPT
PROMPT === ASM disks with problems (not NORMAL / not ONLINE) — V$ASM_DISK ===
COLUMN dg_name    FORMAT A20
COLUMN disk_name  FORMAT A26
COLUMN mount_status FORMAT A14
COLUMN mode_status  FORMAT A14
COLUMN state        FORMAT A12
SELECT dg.name                                                  AS dg_name,
       d.name                                                   AS disk_name,
       d.mount_status                                           AS mount_status,
       d.mode_status                                            AS mode_status,
       d.state                                                  AS state,
       d.failgroup                                              AS failgroup
FROM   v$asm_disk d
JOIN   v$asm_diskgroup dg ON dg.group_number = d.group_number
WHERE  d.mount_status <> 'CACHED'
   OR  d.mode_status  <> 'ONLINE'
   OR  d.state        <> 'NORMAL'
ORDER  BY dg.name, d.name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL asm_visible=' || CASE WHEN COUNT(*) > 0 THEN '1' ELSE '0' END FROM v$asm_diskgroup;
SELECT 'KEYVAL asm_diskgroup_count=' || TO_CHAR(COUNT(*)) FROM v$asm_diskgroup;
SELECT 'KEYVAL asm_max_pct_used=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN total_mb > 0 THEN 100*(total_mb-free_mb)/total_mb ELSE 0 END), 2)), '0')
FROM v$asm_diskgroup;
SELECT 'KEYVAL asm_dg_not_mounted=' || TO_CHAR(COUNT(*)) FROM v$asm_diskgroup WHERE state <> 'CONNECTED' AND state <> 'MOUNTED';
SELECT 'KEYVAL asm_disks_degraded=' || TO_CHAR(COUNT(*))
FROM v$asm_disk
WHERE mount_status <> 'CACHED' OR mode_status <> 'ONLINE' OR state <> 'NORMAL';
SET HEADING ON

PROMPT === asm_diskgroup_usage.sql complete ===
