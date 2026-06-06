-- TIER: T1 | OBSERVE | read-only readiness for snapshot / storage-based cloning
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning snapshot-readiness "@sql/snapshot_clone_readiness.sql"
--
-- Purpose: confirm the database is in a state safe to snapshot at the storage layer
-- (ASM/NFS/array snapshot, or Oracle "snapshot clone" of a test master). A storage
-- snapshot of an OPEN database is only crash-consistent; for an application-consistent
-- snapshot the DB must be in hot-backup mode (BEGIN BACKUP) or cleanly shut down.
-- This script reports the facts the wrapper needs and gates on datafile/backup state.
-- NOTHING is changed.
--
-- Works on 19c and 23ai. V$BACKUP / V$DATAFILE / V$DATABASE stable across both.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 300
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 3

PROMPT === Snapshot / storage-clone readiness ===

PROMPT --- database state ---
SELECT name, db_unique_name, database_role, open_mode, log_mode,
       controlfile_type, force_logging
FROM   v$database;

PROMPT --- per-datafile hot-backup status (ACTIVE = currently in BEGIN BACKUP) ---
SELECT b.status,
       COUNT(*) AS file_cnt
FROM   v$backup b
GROUP  BY b.status
ORDER  BY b.status;

PROMPT --- files NOT in NORMAL/ONLINE (must be clean before a consistent snapshot) ---
SELECT file#, status, name
FROM   v$datafile
WHERE  status NOT IN ('ONLINE','SYSTEM')
ORDER  BY file#;

PROMPT --- pluggable databases (each clone must account for PDB scope) ---
SELECT con_id, name, open_mode, restricted
FROM   v$pdbs ORDER BY con_id;

PROMPT --- last archived log (note SCN/time so the clone can be recovered to it) ---
SELECT thread#, MAX(sequence#) AS last_seq, MAX(next_change#) AS next_scn
FROM   v$archived_log WHERE dest_id = 1 GROUP BY thread# ORDER BY thread#;

-- Gate: a snapshot taken while ANY datafile is mid-recovery / offline yields an
-- unrecoverable clone. Raise ERR_PRECHECK (exit 3) if files are not in a snapshot-safe
-- state. (Hot-backup ACTIVE is allowed and expected for an online snapshot.)
DECLARE
  v_bad INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_bad
  FROM   v$datafile
  WHERE  status NOT IN ('ONLINE','SYSTEM');
  IF v_bad > 0 THEN
    RAISE_APPLICATION_ERROR(-20070,
      v_bad||' datafile(s) are OFFLINE/RECOVER and NOT snapshot-safe. Resolve before cloning.');
  END IF;
  DBMS_OUTPUT.PUT_LINE('Snapshot readiness: all datafiles in a snapshot-safe state.');
END;
/

PROMPT === Snapshot / storage-clone readiness complete ===
