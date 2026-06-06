-- TIER: T1 | OBSERVE | read-only pre-flight for RMAN DUPLICATE (database clone)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning clone-db-precheck "@sql/clone_db_precheck.sql"
--
-- Purpose: confirm the SOURCE (target) database is in a state suitable to be the
-- source of an RMAN DUPLICATE, and surface the facts an operator needs to size and
-- script the clone (archivelog mode, db_name, version, multitenant flag, datafile
-- footprint, last available backup). NO data is changed.
--
-- Run this read-only PRECHECK directly via dba_ai_conn (sqlcl-mcp). The actual
-- DUPLICATE (which creates/overwrites the auxiliary DB) is TIER-3 and lives in
-- references/runbooks.md#clone-db ; this script never performs it.
--
-- Works on Oracle 19c and 23ai, Enterprise Edition. 23ai is CDB-only; the
-- multitenant flag below tells the wrapper which DUPLICATE form to template.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 3

COLUMN name           FORMAT A20
COLUMN log_mode       FORMAT A14
COLUMN cdb            FORMAT A5
COLUMN open_mode      FORMAT A12
COLUMN database_role  FORMAT A18
COLUMN version        FORMAT A16
COLUMN gb             FORMAT 999999.99

PROMPT === Source database identity / mode (RMAN DUPLICATE source) ===
SELECT d.name, d.log_mode, d.cdb, d.open_mode, d.database_role,
       (SELECT version_full FROM v$instance) AS version
FROM   v$database d;

PROMPT === Datafile + tempfile footprint (size the auxiliary destination) ===
SELECT 'DATAFILES' AS kind, COUNT(*) AS files, SUM(bytes)/1024/1024/1024 AS gb FROM v$datafile
UNION ALL
SELECT 'TEMPFILES', COUNT(*), NVL(SUM(bytes),0)/1024/1024/1024 FROM v$tempfile
UNION ALL
SELECT 'REDO', COUNT(*), SUM(bytes)/1024/1024/1024 FROM v$log;

PROMPT === Pluggable databases (clone scope hint; empty on non-CDB 19c) ===
COLUMN pdb_name FORMAT A30
SELECT name AS pdb_name, open_mode FROM v$pdbs ORDER BY name;

PROMPT === Most recent RMAN backup available as a DUPLICATE source (FROM ACTIVE vs backup) ===
COLUMN input_type FORMAT A14
COLUMN status     FORMAT A12
SELECT input_type, status,
       TO_CHAR(end_time,'YYYY-MM-DD HH24:MI:SS') AS end_time
FROM   v$rman_backup_job_details
ORDER  BY end_time DESC
FETCH  FIRST 5 ROWS ONLY;

-- Hard gate: a DUPLICATE source must be in ARCHIVELOG mode (for DUPLICATE FROM
-- ACTIVE DATABASE and for backup-based duplicate with recovery). Fail the precheck
-- (exit 3 = ERR_PRECHECK) otherwise so the wrapper aborts before any host action.
DECLARE
  v_log_mode v$database.log_mode%TYPE;
BEGIN
  SELECT log_mode INTO v_log_mode FROM v$database;
  IF v_log_mode <> 'ARCHIVELOG' THEN
    RAISE_APPLICATION_ERROR(-20100,
      'Source database is in '||v_log_mode||' mode; RMAN DUPLICATE requires ARCHIVELOG.');
  END IF;
END;
/

PROMPT === clone source precheck complete ===
