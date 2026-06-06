-- TIER: T2 | REVERSIBLE | refresh an existing refreshable-clone PDB (run via dba_ai_conn)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning pdb-refresh "DEFINE TGT_PDB=SALES_TEST @sql/pdb_refresh.sql"
--
-- Purpose: pull the latest redo from the source into an existing REFRESHABLE clone
-- PDB (REFRESH MODE MANUAL or EVERY). This is the recurring "refresh non-prod from
-- prod" action. It is reversible in the sense that the clone can simply be dropped;
-- a refresh itself is forward-only (it advances the clone to the source's state).
--
-- The caller MUST DEFINE:
--   DEFINE TGT_PDB = SALES_TEST      -- the refreshable clone PDB to refresh
--
-- Idempotency: if the PDB is not a refreshable clone, this is a no-op (prints NOOP,
-- exits 0). If it IS refreshable, REFRESH is itself naturally idempotent — refreshing
-- when already current applies zero redo. Re-runnable safely.
--
-- Sequence required by Oracle: a refreshable clone must be CLOSED (MOUNTED) to
-- refresh; we close -> refresh -> (optionally) reopen READ ONLY. We leave it MOUNTED
-- so the next scheduled refresh can proceed without manual close.
--
-- 19c & 23ai: identical. WHENEVER SQLERROR exits 1 so the wrapper postcheck catches
-- ORA-65261 (not a refreshable PDB) etc.

SET FEEDBACK ON
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

DECLARE
  v_tgt     VARCHAR2(128) := UPPER('&TGT_PDB');
  v_mode    dba_pdbs.refresh_mode%TYPE;
  v_open    VARCHAR2(40);
BEGIN
  SELECT MAX(refresh_mode) INTO v_mode FROM dba_pdbs WHERE UPPER(pdb_name) = v_tgt;
  IF v_mode IS NULL OR v_mode = 'NONE' THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||v_tgt||' is not a refreshable clone (refresh_mode='||
                         NVL(v_mode,'<absent>')||'); nothing to refresh.');
    RETURN;
  END IF;

  -- Refresh requires the PDB closed.
  BEGIN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_tgt||'" CLOSE IMMEDIATE';
  EXCEPTION WHEN OTHERS THEN
    -- ORA-65020 already closed -> fine; re-raise anything else.
    IF SQLCODE <> -65020 THEN RAISE; END IF;
  END;

  EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_tgt||'" REFRESH';
  DBMS_OUTPUT.PUT_LINE('REFRESHED: '||v_tgt||' (mode '||v_mode||')');

  -- Leave it MOUNTED for the next refresh. Operators who need to read it can
  -- ALTER PLUGGABLE DATABASE ... OPEN READ ONLY between refreshes.
END;
/

PROMPT === refreshable clone state after refresh ===
COLUMN pdb_name     FORMAT A30
COLUMN refresh_mode FORMAT A12
COLUMN open_mode    FORMAT A12
SELECT p.pdb_name, p.refresh_mode, v.open_mode
FROM   dba_pdbs p JOIN v$pdbs v ON v.name = p.pdb_name
WHERE  UPPER(p.pdb_name) = UPPER('&TGT_PDB');

PROMPT === pdb refresh complete ===
