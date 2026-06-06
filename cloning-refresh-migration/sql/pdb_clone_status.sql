-- TIER: T1 | OBSERVE | read-only status of a (clone) PDB (precheck / postcheck helper)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning pdb-clone-postcheck "DEFINE TGT_PDB=SALES_TEST DEFINE EXPECT=OPEN @sql/pdb_clone_status.sql"
--
-- Purpose: report the state of a target PDB and, when EXPECT is set, assert it.
-- Used as both the PRECHECK (EXPECT=ABSENT: target must not yet exist) and the
-- POSTCHECK (EXPECT=OPEN for a plain clone, EXPECT=MOUNTED for a refreshable clone)
-- for scripts/pdb_clone_refresh.{sh,ps1}.
--
-- Caller DEFINEs:
--   DEFINE TGT_PDB = SALES_TEST
--   DEFINE EXPECT  = ABSENT | OPEN | MOUNTED | REFRESHABLE   (assertion; NONE = report only)
--
-- Exit 3 (ERR_PRECHECK) when used as precheck-style assertion failure; the wrapper
-- maps connect_db non-zero to the appropriate stage. Read-only; changes nothing.
-- 19c & 23ai: stable (DBA_PDBS, V$PDBS).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT 3

COLUMN pdb_name     FORMAT A30
COLUMN open_mode    FORMAT A12
COLUMN restricted   FORMAT A10
COLUMN refresh_mode FORMAT A12

PROMPT === PDB status: &TGT_PDB ===
SELECT p.pdb_name, v.open_mode, v.restricted, p.refresh_mode
FROM   dba_pdbs p LEFT JOIN v$pdbs v ON v.name = p.pdb_name
WHERE  UPPER(p.pdb_name) = UPPER('&TGT_PDB');

DECLARE
  v_tgt     VARCHAR2(128) := UPPER('&TGT_PDB');
  v_expect  VARCHAR2(20)  := UPPER('&EXPECT');
  v_cnt     INTEGER;
  v_open    VARCHAR2(40);
  v_mode    VARCHAR2(40);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_pdbs WHERE UPPER(pdb_name) = v_tgt;

  IF v_expect = 'NONE' OR v_expect IS NULL THEN
    RETURN;  -- report-only
  END IF;

  IF v_expect = 'ABSENT' THEN
    IF v_cnt > 0 THEN
      RAISE_APPLICATION_ERROR(-20110,
        'Target PDB '||v_tgt||' already exists; expected ABSENT (precheck).');
    END IF;
    RETURN;
  END IF;

  -- For all other expectations the PDB must exist first.
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20111,
      'Target PDB '||v_tgt||' does not exist; expected '||v_expect||'.');
  END IF;

  SELECT MAX(open_mode) INTO v_open FROM v$pdbs WHERE UPPER(name) = v_tgt;
  SELECT MAX(refresh_mode) INTO v_mode FROM dba_pdbs WHERE UPPER(pdb_name) = v_tgt;

  IF v_expect = 'OPEN' AND v_open NOT LIKE 'READ WRITE%' THEN
    RAISE_APPLICATION_ERROR(-20112,
      'PDB '||v_tgt||' open_mode='||NVL(v_open,'<none>')||'; expected READ WRITE.');
  ELSIF v_expect = 'MOUNTED' AND v_open <> 'MOUNTED' THEN
    RAISE_APPLICATION_ERROR(-20113,
      'PDB '||v_tgt||' open_mode='||NVL(v_open,'<none>')||'; expected MOUNTED.');
  ELSIF v_expect = 'REFRESHABLE' AND (v_mode IS NULL OR v_mode = 'NONE') THEN
    RAISE_APPLICATION_ERROR(-20114,
      'PDB '||v_tgt||' refresh_mode='||NVL(v_mode,'<none>')||'; expected a refreshable clone.');
  END IF;
END;
/

PROMPT === pdb status check complete ===
