-- TIER: T1 | OBSERVE | read-only CDB/PDB status + open mode + saved-state report
-- Run via: connect_db multitenant pdb-status "@sql/pdb_status.sql"
--          (SQLcl MCP run-sql on dba_ai_conn, wallet-backed; never SYS/SYSTEM)
--
-- Reports, for every pluggable database in the container:
--   * open_mode (MOUNTED / READ ONLY / READ WRITE / MIGRATE) and restricted flag
--   * recovery/foreign/proxy/application-root attributes
--   * whether the current open_mode is PRESERVED across CDB restart (saved state)
--   * total open violations (PDB_PLUG_IN_VIOLATIONS) per PDB
--   * container-level summary counts as KEYVAL lines for downstream metrics
--
-- Read-only. No DDL, no ALTER PLUGGABLE DATABASE. Stable on 19c and 23ai.
-- 23ai note: CDB$ROOT may report additional PDBs and lockdown columns; the
-- queries below select only columns present in both releases.

SET FEEDBACK OFF
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR CONTINUE

PROMPT === Container / instance context ===
COLUMN cdb           FORMAT A4
COLUMN name          FORMAT A20
COLUMN db_version    FORMAT A14
SELECT (SELECT cdb FROM v$database)              AS cdb,
       (SELECT name FROM v$database)             AS name,
       (SELECT version_full FROM v$instance)     AS db_version
FROM   dual;

PROMPT
PROMPT === PDB inventory and open mode (V$PDBS + CDB_PDBS) ===
COLUMN pdb_name      FORMAT A24
COLUMN open_mode     FORMAT A12
COLUMN restricted    FORMAT A4
COLUMN status        FORMAT A12
COLUMN saved_state   FORMAT A11 HEADING 'SAVED_STATE'
SELECT p.con_id,
       p.name                              AS pdb_name,
       p.open_mode,
       p.restricted,
       cp.status,
       NVL((SELECT MAX(s.state)
            FROM   dba_pdb_saved_states s
            WHERE  s.con_id = p.con_id), '-') AS saved_state
FROM   v$pdbs p
LEFT JOIN cdb_pdbs cp ON cp.pdb_id = p.con_id
ORDER  BY p.con_id;

PROMPT
PROMPT === PDB plug-in / open violations (must be 0 for a clean OPEN) ===
COLUMN name          FORMAT A24
COLUMN cause         FORMAT A20
COLUMN type          FORMAT A8
COLUMN message       FORMAT A60 WORD_WRAPPED
SELECT name, cause, type, status, message
FROM   pdb_plug_in_violations
WHERE  status <> 'RESOLVED'
ORDER  BY name, time;

PROMPT
PROMPT === KEYVAL metrics (parsed by the wrapper for alerting) ===
SET HEADING OFF
SELECT 'KEYVAL total_pdbs='        || COUNT(*)                                              FROM cdb_pdbs;
SELECT 'KEYVAL pdbs_read_write='   || COUNT(*) FROM v$pdbs WHERE open_mode = 'READ WRITE';
SELECT 'KEYVAL pdbs_mounted='      || COUNT(*) FROM v$pdbs WHERE open_mode = 'MOUNTED';
SELECT 'KEYVAL pdbs_restricted='   || COUNT(*) FROM v$pdbs WHERE restricted = 'YES';
SELECT 'KEYVAL unresolved_violations=' || COUNT(*) FROM pdb_plug_in_violations WHERE status <> 'RESOLVED';
SET HEADING ON
