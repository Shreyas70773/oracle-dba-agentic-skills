-- TIER: T2 | REVERSIBLE | unplug a PDB to a manifest (PDB stays as UNPLUGGED metadata)
-- Run via: connect_db multitenant pdb-unplug "@sql/pdb_unplug.sql"
--
-- Caller DEFINEs before running:
--   DEFINE PDB_NAME  = <pluggable_database_name>
--   DEFINE MANIFEST  = <absolute path to the .xml (or .pdb archive) to write>
--   DEFINE ARCHIVE   = XML | PDB           (PDB => single .pdb archive incl. datafiles)
--
-- Behaviour (idempotent):
--   * If the PDB is already UNPLUGGED (CDB_PDBS.STATUS='UNPLUGGED') -> NOOP.
--   * Else: close the PDB (required before unplug), then
--       ALTER PLUGGABLE DATABASE <name> UNPLUG INTO '<manifest>'.
--   UNPLUG writes a manifest describing the PDB's datafiles but LEAVES the PDB
--   defined in the CDB in UNPLUGGED state (datafiles remain on disk). It is
--   therefore REVERSIBLE in two ways:
--     (a) re-open is blocked, but you can DROP ... KEEP DATAFILES then plug it back
--         from the manifest (see runbooks.md#pdb-plug), or
--     (b) if you change your mind before dropping, the PDB is still listed.
--   The DESTRUCTIVE part (DROP PLUGGABLE DATABASE ... KEEP/INCLUDING DATAFILES and
--   the subsequent PLUG on another CDB) is TIER 3 -> runbooks.md#pdb-plug.
--
-- This script ONLY closes + writes the manifest; it does NOT drop the PDB.
-- 23ai also supports UNPLUG INTO '<file>.pdb' (single archive); 19c supports both
-- .xml and .pdb. The wrapper validates the manifest directory is writable.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_pdb      VARCHAR2(128)  := UPPER('&PDB_NAME');
  v_manifest VARCHAR2(1024) := '&MANIFEST';
  v_status   VARCHAR2(16);
  v_mode     VARCHAR2(16);
BEGIN
  SELECT status INTO v_status FROM cdb_pdbs WHERE UPPER(pdb_name) = v_pdb;

  IF v_status = 'UNPLUGGED' THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||v_pdb||' is already UNPLUGGED.');
    RETURN;
  END IF;

  -- Must be closed before unplug.
  SELECT open_mode INTO v_mode FROM v$pdbs WHERE name = v_pdb;
  IF v_mode <> 'MOUNTED' THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_pdb||'" CLOSE IMMEDIATE';
    DBMS_OUTPUT.PUT_LINE('OK: closed PDB '||v_pdb||' prior to unplug.');
  END IF;

  EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_pdb||'" UNPLUG INTO '''||v_manifest||'''';
  DBMS_OUTPUT.PUT_LINE('OK: unplugged PDB '||v_pdb||' to manifest '||v_manifest||'.');
  DBMS_OUTPUT.PUT_LINE('INFO: PDB is now UNPLUGGED. To free the slot, DROP ... KEEP DATAFILES'
                       ||' then plug elsewhere (TIER 3 -> runbooks.md#pdb-plug).');
END;
/

COLUMN pdb_name FORMAT A24
COLUMN status   FORMAT A12
SELECT pdb_name, status FROM cdb_pdbs WHERE UPPER(pdb_name) = UPPER('&PDB_NAME');
