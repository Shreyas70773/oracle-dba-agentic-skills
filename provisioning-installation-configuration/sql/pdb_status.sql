-- TIER: T1 | OBSERVE | list pluggable databases & their open state (read-only)
-- Run via SQLcl MCP run-sql on dba_ai_conn (mechanism: sqlcl-mcp).
-- Wrapper invocation: connect_db provisioning pdb-status "@sql/pdb_status.sql"
--
-- Read-only. Used as both a standalone status report and the precheck/postcheck
-- helper for pdb_create.sql. Stable across 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN cdb            FORMAT A4
COLUMN con_name       FORMAT A20
PROMPT === Container identity (must be CDB=YES, CON_NAME=CDB$ROOT to create PDBs) ===
SELECT (SELECT cdb FROM v$database) AS cdb,
       SYS_CONTEXT('USERENV','CON_NAME') AS con_name
FROM dual;

COLUMN name        FORMAT A30
COLUMN open_mode   FORMAT A12
COLUMN restricted  FORMAT A4
COLUMN total_size_gb FORMAT 999G999D99
PROMPT === Pluggable databases (V$PDBS) ===
SELECT p.name,
       p.open_mode,
       p.restricted,
       ROUND(NVL(SUM(d.bytes),0)/1024/1024/1024,2) AS total_size_gb
FROM   v$pdbs p
LEFT   JOIN cdb_data_files d ON d.con_id = p.con_id
GROUP  BY p.name, p.open_mode, p.restricted
ORDER  BY p.name;

PROMPT === Saved-state (auto-open) configuration (DBA_PDB_SAVED_STATES) ===
COLUMN con_name   FORMAT A30
COLUMN state      FORMAT A12
SELECT con_name, state, restricted
FROM   dba_pdb_saved_states
ORDER  BY con_name;

PROMPT === end of PDB status ===
