-- TIER: T1 | OBSERVE | verify a multitenant CDB is healthy after creation (read-only)
-- Run via SQLcl MCP run-sql on dba_ai_conn (mechanism: sqlcl-mcp).
-- Wrapper invocation: connect_db provisioning cdb-verify "@sql/cdb_verify.sql"
--
-- Postcheck for the DBCA-created CDB (create_cdb_dbca.sh/.ps1). Confirms the
-- instance is OPEN, the database is a CDB, PDB$SEED is present and READ ONLY,
-- and reports component/option status. Read-only. Stable across 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN name        FORMAT A12
COLUMN cdb         FORMAT A4
COLUMN open_mode   FORMAT A12
COLUMN database_role FORMAT A18
COLUMN log_mode    FORMAT A12
PROMPT === Database identity (expect CDB=YES, OPEN READ WRITE) ===
SELECT name, cdb, open_mode, database_role, log_mode FROM v$database;

COLUMN instance_name FORMAT A16
COLUMN status        FORMAT A12
COLUMN version       FORMAT A20
PROMPT === Instance ===
SELECT instance_name, status, version FROM v$instance;

COLUMN name      FORMAT A20
COLUMN open_mode FORMAT A12
PROMPT === Containers (expect CDB$ROOT OPEN, PDB$SEED READ ONLY) ===
SELECT name, open_mode FROM v$pdbs ORDER BY con_id;

COLUMN comp_name FORMAT A40
COLUMN version   FORMAT A16
COLUMN status    FORMAT A12
PROMPT === Registry components (DBA_REGISTRY) ===
SELECT comp_name, version, status FROM dba_registry ORDER BY comp_name;

PROMPT === end of CDB verification ===
