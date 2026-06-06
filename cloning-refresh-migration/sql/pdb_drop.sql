-- TIER: T3 | DESTRUCTIVE | DROP a clone PDB (rollback / teardown of a non-prod clone)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning pdb-drop "DEFINE TGT_PDB=SALES_TEST @sql/pdb_drop.sql"
--
-- Purpose: remove a CLONE PDB created by sql/pdb_clone.sql. This is the documented
-- ROLLBACK for a PDB clone/refresh and a teardown for ephemeral non-prod PDBs.
-- DROPPING A PDB DELETES ITS DATAFILES (INCLUDING DATAFILES) and is IRREVERSIBLE.
--
-- *** TIER-3: NEVER auto-executed. ***
-- The wrapper scripts/pdb_clone_refresh.{sh,ps1} do NOT call this directly. A human
-- operator runs it by hand (or via a gated runbook step) after passing
-- require_approval_token. See references/runbooks.md#pdb-clone for the full
-- pre-flight checklist and the approval gate. A SAFETY GUARD below refuses to drop a
-- PDB whose name does not look like a clone/non-prod PDB unless FORCE_DROP=YES.
--
-- Caller DEFINEs:
--   DEFINE TGT_PDB    = SALES_TEST   -- PDB to drop (must be a clone / non-prod)
--   DEFINE FORCE_DROP = NO           -- YES to bypass the name-pattern safety guard
--
-- 19c & 23ai: identical. INCLUDING DATAFILES reclaims storage; without a name guard
-- this is exactly the kind of command that destroys the wrong database — hence T3.

SET FEEDBACK ON
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

DECLARE
  v_tgt   VARCHAR2(128) := UPPER('&TGT_PDB');
  v_force VARCHAR2(8)   := UPPER('&FORCE_DROP');
  v_cnt   INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_pdbs WHERE UPPER(pdb_name) = v_tgt;
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||v_tgt||' does not exist; nothing to drop.');
    RETURN;
  END IF;

  -- Safety guard: only drop PDBs that look like clones/non-prod unless forced.
  IF v_force <> 'YES'
     AND NOT REGEXP_LIKE(v_tgt, '(_TEST|_DEV|_QA|_STAGE|_CLONE|_TMP|_REFRESH)$') THEN
    RAISE_APPLICATION_ERROR(-20170,
      'Refusing to drop PDB '||v_tgt||': name does not match a clone/non-prod pattern. '||
      'Set FORCE_DROP=YES only if you are certain (this DELETES datafiles).');
  END IF;

  EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_tgt||'" CLOSE IMMEDIATE';
  EXECUTE IMMEDIATE 'DROP PLUGGABLE DATABASE "'||v_tgt||'" INCLUDING DATAFILES';
  DBMS_OUTPUT.PUT_LINE('DROPPED (including datafiles): '||v_tgt);
END;
/

PROMPT === pdb drop complete ===
