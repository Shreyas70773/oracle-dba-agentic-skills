-- TIER: T2 | REVERSIBLE | create an ASM disk group (idempotent)
-- Run on the +ASM (Grid Infrastructure) instance AS SYSASM by the wrapper script
-- asm_diskgroup.sh/.ps1 (mechanism: script). This file is NOT run through the
-- SQLcl MCP / dba_ai_conn: ASM disk-group DDL must execute on the local +ASM
-- instance with SYSASM, which is a host/grid operation, not an in-DB one. The
-- wrapper resolves the SYSASM connection via OS authentication (grid OS group),
-- never plaintext credentials.
--
-- Caller DEFINEs before running (wrapper substitutes validated, identifier-checked
-- values — never raw user text):
--   DEFINE DG_NAME      = <disk_group_name>           -- e.g. DATA
--   DEFINE REDUNDANCY   = <EXTERNAL|NORMAL|HIGH>       -- validated by wrapper
--   DEFINE DISK_SPEC    = <ASM disk path clause>       -- e.g. 'ORCL:DISK1','ORCL:DISK2'
--                                                         or '/dev/oracleasm/disks/DISK*'
--   DEFINE AU_SIZE      = <1|2|4|8|16|32|64>           -- MB; default 4 (wrapper default)
--   DEFINE COMPAT_ASM   = <e.g. 19.0.0.0 | 23.0.0.0>   -- COMPATIBLE.ASM
--   DEFINE COMPAT_RDBMS = <e.g. 19.0.0.0 | 23.0.0.0>   -- COMPATIBLE.RDBMS
--
-- Behaviour:
--   * If a mounted disk group with this name already EXISTS -> no-op (prints NOOP),
--     exit 0. Re-runnable.
--   * Otherwise CREATE DISKGROUP with the requested redundancy, AU size, and
--     COMPATIBLE attributes, then it is auto-mounted on this node.
--
-- Reversible: a disk group can be dismounted/dropped (DROP DISKGROUP) — but that
-- is DESTRUCTIVE (T3) and lives in runbooks.md#asm-dg-drop, never automated here.
-- Stable across 19c and 23ai (23ai: Flex/Extended ASM attribute defaults differ;
-- see version-notes.md). 'Partial' automation: create is automated; rebalance
-- power changes, ADD/DROP DISK and DROP DISKGROUP are runbook-gated.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt   INTEGER;
  v_dg    VARCHAR2(30) := UPPER('&DG_NAME');
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   v$asm_diskgroup
  WHERE  UPPER(name) = v_dg;

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: ASM disk group '||v_dg||' already exists/mounted.');
  ELSE
    EXECUTE IMMEDIATE
      'CREATE DISKGROUP "'||v_dg||'" &REDUNDANCY REDUNDANCY '||
      'DISK &DISK_SPEC '||
      'ATTRIBUTE '||
        '''au_size''=''&AU_SIZE.M'', '||
        '''compatible.asm''=''&COMPAT_ASM'', '||
        '''compatible.rdbms''=''&COMPAT_RDBMS''';
    DBMS_OUTPUT.PUT_LINE('OK: created ASM disk group '||v_dg||'.');
  END IF;
END;
/

-- Echo the resulting disk group + member disks for the operator / postcheck.
COLUMN name          FORMAT A20
COLUMN state         FORMAT A12
COLUMN type          FORMAT A8
COLUMN total_mb      FORMAT 999,999,999
COLUMN free_mb       FORMAT 999,999,999
SELECT name, state, type, total_mb, free_mb
FROM   v$asm_diskgroup
WHERE  UPPER(name) = UPPER('&DG_NAME');

COLUMN path          FORMAT A40
COLUMN mount_status  FORMAT A10
COLUMN header_status FORMAT A12
SELECT d.path, d.mount_status, d.header_status, d.total_mb
FROM   v$asm_disk d
JOIN   v$asm_diskgroup g ON g.group_number = d.group_number
WHERE  UPPER(g.name) = UPPER('&DG_NAME')
ORDER  BY d.path;
