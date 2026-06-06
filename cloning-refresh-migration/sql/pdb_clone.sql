-- TIER: T2 | REVERSIBLE | in-DB PDB clone / refreshable-clone creation (run via dba_ai_conn)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning pdb-clone "<preamble defining binds> @sql/pdb_clone.sql"
--
-- Purpose: create a hot (online) clone of a source PDB into the local CDB, OR a
-- refreshable clone (manual / automatic refresh) used for non-prod refreshes.
-- Reversible: the resulting clone PDB can be dropped (see sql/pdb_drop.sql). This
-- script is invoked by scripts/pdb_clone_refresh.{sh,ps1} only when --execute is set.
--
-- The CALLER MUST set these SQLcl substitution variables in a preamble BEFORE @-ing
-- this script (the wrapper DEFINEs them from CLI args):
--   DEFINE SRC_PDB    = SALES_PROD        -- source PDB name (must be OPEN READ ... in same/linked CDB)
--   DEFINE TGT_PDB    = SALES_TEST        -- new clone PDB name (must NOT already exist)
--   DEFINE DB_LINK    = NONE              -- remote source: DB link name ; NONE for local clone
--   DEFINE REFRESH    = NONE              -- NONE | MANUAL | EVERY  (refreshable clone mode)
--   DEFINE REFRESH_MINS = 60             -- interval minutes when REFRESH=EVERY
--   DEFINE FILE_CONVERT = NONE            -- 'src_path','tgt_path' pairs or NONE (OMF/PDB_FILE_NAME_CONVERT)
--
-- Idempotency: if TGT_PDB already exists this script does nothing and exits 0
-- (the wrapper reports outcome=noop). Re-runnable safely.
--
-- 19c vs 23ai: local & remote hot clone and refreshable clone are supported on both
-- EE. 23ai is CDB-only. Syntax below is identical across versions; deltas (if any
-- observed at your site) go in references/version-notes.md.

SET FEEDBACK ON
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

-- Guard: target must not already exist (idempotent no-op). We branch entirely in
-- PL/SQL so the script is non-interactive and re-runnable.
DECLARE
  v_tgt        VARCHAR2(128) := UPPER('&TGT_PDB');
  v_src        VARCHAR2(128) := UPPER('&SRC_PDB');
  v_link       VARCHAR2(128) := UPPER('&DB_LINK');
  v_refresh    VARCHAR2(16)  := UPPER('&REFRESH');
  v_mins       VARCHAR2(16)  := '&REFRESH_MINS';
  v_fconv      VARCHAR2(4000):= '&FILE_CONVERT';
  v_exists     INTEGER;
  v_sql        VARCHAR2(8000);
  v_from       VARCHAR2(512);
  v_clause     VARCHAR2(2000) := '';
BEGIN
  SELECT COUNT(*) INTO v_exists FROM dba_pdbs WHERE UPPER(pdb_name) = v_tgt;
  IF v_exists > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||v_tgt||' already exists; nothing to do.');
    RETURN;
  END IF;

  -- Source clause: local clone vs remote-over-DB-link clone.
  IF v_link = 'NONE' OR v_link IS NULL THEN
    v_from := 'FROM "'||v_src||'"';
  ELSE
    v_from := 'FROM "'||v_src||'"@"'||v_link||'"';
  END IF;

  -- Optional file name conversion (non-OMF targets).
  IF v_fconv <> 'NONE' AND v_fconv IS NOT NULL THEN
    v_clause := v_clause||' FILE_NAME_CONVERT=('||v_fconv||')';
  END IF;

  -- Refreshable clone modes (used for repeatable non-prod refreshes).
  IF v_refresh = 'MANUAL' THEN
    v_clause := v_clause||' REFRESH MODE MANUAL';
  ELSIF v_refresh = 'EVERY' THEN
    v_clause := v_clause||' REFRESH MODE EVERY '||v_mins||' MINUTES';
  END IF;

  v_sql := 'CREATE PLUGGABLE DATABASE "'||v_tgt||'" '||v_from||v_clause;
  DBMS_OUTPUT.PUT_LINE('EXEC: '||v_sql);
  EXECUTE IMMEDIATE v_sql;

  -- A non-refreshable clone is opened READ WRITE for use; refreshable clones must
  -- stay MOUNTED (they can only be opened READ ONLY between refreshes).
  IF v_refresh = 'NONE' OR v_refresh IS NULL THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_tgt||'" OPEN READ WRITE';
    DBMS_OUTPUT.PUT_LINE('OPENED READ WRITE: '||v_tgt);
  ELSE
    DBMS_OUTPUT.PUT_LINE('REFRESHABLE clone created (left MOUNTED): '||v_tgt);
  END IF;
END;
/

PROMPT === resulting PDB state ===
COLUMN pdb_name FORMAT A30
COLUMN open_mode FORMAT A12
COLUMN refresh_mode FORMAT A12
SELECT p.pdb_name, v.open_mode, p.refresh_mode
FROM   dba_pdbs p JOIN v$pdbs v ON v.name = p.pdb_name
WHERE  UPPER(p.pdb_name) = UPPER('&TGT_PDB');

PROMPT === pdb clone complete ===
