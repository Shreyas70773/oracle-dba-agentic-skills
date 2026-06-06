-- TIER: T2 | REVERSIBLE | local hot clone of a PDB (idempotent)
-- Run via: connect_db multitenant pdb-clone "@sql/pdb_clone.sql"
--
-- Caller DEFINEs before running:
--   DEFINE SRC_PDB    = <source_pdb_name>           (must exist; opened READ WRITE for hot clone)
--   DEFINE TGT_PDB    = <new_pdb_name>              (must NOT already exist)
--   DEFINE CLONE_KIND = FULL | SNAPSHOT             (SNAPSHOT = SNAPSHOT COPY, needs CoW/ACFS/ASM storage)
--   DEFINE FILE_CONV  = <empty> | <from,to[,from,to...]>  (FILE_NAME_CONVERT pairs; empty => OMF / PDB_FILE_NAME_CONVERT)
--   DEFINE STORAGE_MAX= <empty> | <e.g. 50G>        (STORAGE (MAXSIZE ...)); empty => UNLIMITED
--
-- Behaviour (idempotent):
--   * If TGT_PDB already exists in CDB_PDBS -> NOOP (prints NOOP, no DDL).
--   * Else CREATE PLUGGABLE DATABASE <tgt> FROM <src> [SNAPSHOT COPY]
--          [FILE_NAME_CONVERT=(...)] [STORAGE (MAXSIZE ...)].
--   The new PDB is created MOUNTED; the wrapper opens it afterwards via
--   pdb_open_close.sql so the open is logged/postchecked separately.
--
-- Reversible: a clone is undone by DROP PLUGGABLE DATABASE <tgt> INCLUDING DATAFILES,
-- which is TIER 3 (destructive) -> references/runbooks.md#pdb-drop. This script only
-- CREATES; it never drops. Local hot clone needs the source in ARCHIVELOG + local undo.
-- 19c and 23ai: syntax identical. 23ai improves refreshable-clone / split-mirror;
-- those variants live in the relocation/refresh runbook.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_src   VARCHAR2(128) := UPPER('&SRC_PDB');
  v_tgt   VARCHAR2(128) := UPPER('&TGT_PDB');
  v_kind  VARCHAR2(16)  := UPPER('&CLONE_KIND');
  v_conv  VARCHAR2(2000):= '&FILE_CONV';
  v_max   VARCHAR2(64)  := '&STORAGE_MAX';
  v_cnt   INTEGER;
  v_src_cnt INTEGER;
  v_sql   VARCHAR2(4000);
  v_pairs VARCHAR2(2000);
BEGIN
  -- Target already present? idempotent no-op.
  SELECT COUNT(*) INTO v_cnt FROM cdb_pdbs WHERE UPPER(pdb_name) = v_tgt;
  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: target PDB '||v_tgt||' already exists.');
    RETURN;
  END IF;

  -- Source must exist.
  SELECT COUNT(*) INTO v_src_cnt FROM cdb_pdbs WHERE UPPER(pdb_name) = v_src;
  IF v_src_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20010, 'source PDB '||v_src||' not found in CDB_PDBS');
  END IF;

  v_sql := 'CREATE PLUGGABLE DATABASE "'||v_tgt||'" FROM "'||v_src||'"';

  IF v_kind = 'SNAPSHOT' THEN
    v_sql := v_sql || ' SNAPSHOT COPY';
  END IF;

  IF v_conv IS NOT NULL THEN
    -- Build FILE_NAME_CONVERT=('from','to',...) from a comma list.
    v_pairs := '''' || REPLACE(v_conv, ',', ''',''') || '''';
    v_sql := v_sql || ' FILE_NAME_CONVERT=(' || v_pairs || ')';
  END IF;

  IF v_max IS NOT NULL THEN
    v_sql := v_sql || ' STORAGE (MAXSIZE ' || v_max || ')';
  END IF;

  DBMS_OUTPUT.PUT_LINE('RUN: '||v_sql);
  EXECUTE IMMEDIATE v_sql;
  DBMS_OUTPUT.PUT_LINE('OK: created PDB '||v_tgt||' from '||v_src
                       ||CASE WHEN v_kind='SNAPSHOT' THEN ' (snapshot copy)' ELSE ' (full clone)' END
                       ||'. It is MOUNTED; open it via pdb_open_close.sql.');
END;
/

-- Echo the new PDB row for the operator / postcheck.
COLUMN pdb_name  FORMAT A24
COLUMN status    FORMAT A12
COLUMN snapshot_mode FORMAT A8 HEADING 'SNAP'
SELECT pdb_name, status,
       (SELECT open_mode FROM v$pdbs v WHERE v.name = c.pdb_name) AS open_mode
FROM   cdb_pdbs c
WHERE  UPPER(pdb_name) = UPPER('&TGT_PDB');
