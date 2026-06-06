-- TIER: T1 | OBSERVE | ASM disk group + disk + client status (read-only)
-- Run on the +ASM instance AS SYSASM by the wrapper asm_diskgroup.sh/.ps1
-- (mechanism: script). Read-only. Used as both a standalone status report and the
-- precheck/postcheck helper for asm_diskgroup_create.sql.
-- Stable across 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN instance_name FORMAT A16
COLUMN status        FORMAT A12
PROMPT === ASM instance (expect STATUS=STARTED, this is a +ASM instance) ===
SELECT instance_name, status, version FROM v$instance;

COLUMN name      FORMAT A20
COLUMN state     FORMAT A12
COLUMN type      FORMAT A8
COLUMN total_mb  FORMAT 999,999,999
COLUMN free_mb   FORMAT 999,999,999
COLUMN usable_mb FORMAT 999,999,999 HEADING 'USABLE_FILE_MB'
PROMPT === ASM disk groups (V$ASM_DISKGROUP) ===
SELECT name, state, type, total_mb, free_mb, usable_file_mb AS usable_mb
FROM   v$asm_diskgroup
ORDER  BY name;

COLUMN dg          FORMAT A16
COLUMN path        FORMAT A38
COLUMN mount_status FORMAT A10
COLUMN header_status FORMAT A12
COLUMN mode_status FORMAT A10
PROMPT === ASM disks (V$ASM_DISK) ===
SELECT g.name AS dg, d.path, d.mount_status, d.header_status, d.mode_status, d.total_mb
FROM   v$asm_disk d
LEFT   JOIN v$asm_diskgroup g ON g.group_number = d.group_number
ORDER  BY g.name, d.path;

COLUMN operation FORMAT A10
COLUMN state     FORMAT A10
COLUMN group_number FORMAT 999 HEADING 'DG#'
PROMPT === In-flight rebalance operations (V$ASM_OPERATION) ===
SELECT group_number, operation, state, power, est_minutes
FROM   v$asm_operation
ORDER  BY group_number;

PROMPT === end of ASM status ===
