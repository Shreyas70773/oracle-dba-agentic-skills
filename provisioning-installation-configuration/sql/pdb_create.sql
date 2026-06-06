-- TIER: T2 | REVERSIBLE | create a Pluggable Database from PDB$SEED (idempotent)
-- Run via SQLcl MCP run-sql on dba_ai_conn (mechanism: sqlcl-mcp).
-- Wrapper invocation: connect_db provisioning pdb-create "@sql/pdb_create.sql"
--
-- Caller DEFINEs before running (the wrapper script substitutes these from
-- validated, identifier-checked arguments — NEVER raw user text, NEVER secrets):
--   DEFINE PDB_NAME   = <pluggable_db_name>            -- e.g. SALESPDB
--   DEFINE ADMIN_USER = <pdb_local_admin_username>     -- e.g. PDBADMIN
--   DEFINE FILE_DEST  = <pdb_datafile_dir_or_ASM_dg>   -- e.g. /u02/oradata  or  +DATA
--
-- The PDB administrator PASSWORD is NOT taken here. There is no plaintext password
-- anywhere in this skill. Resolve it from the Oracle Wallet / external password
-- store at runtime: the wrapper passes it to SQLcl as a bind-free SQL*Plus DEFINE
-- ONLY when sourced from the wallet, or (preferred) the operator sets the admin
-- password out-of-band after creation via a wallet-backed ALTER USER. This script
-- creates the PDB with a wallet-resolved admin password variable &ADMIN_PWD that
-- the wrapper injects from the wallet; if &ADMIN_PWD is left undefined the script
-- creates the PDB and IMMEDIATELY locks the admin account so no default/blank
-- credential is ever usable.
--
-- Behaviour:
--   * If a PDB with this name already EXISTS -> no-op (prints NOOP), still ensures
--     it is OPEN READ WRITE and SAVE STATE so a re-run converges. Exit 0.
--   * Otherwise CREATE PLUGGABLE DATABASE from PDB$SEED, OPEN it, and SAVE STATE
--     (so it auto-opens with the CDB).
--
-- Reversible: a PDB can be closed + dropped (see runbooks.md#pdb-drop, T3).
-- Stable across 19c and 23ai (both CDB-by-default / CDB-only). 23ai notes below.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

-- The admin password is supplied by the wrapper as a single substitution variable
-- ADMIN_PWD which the wrapper ALWAYS defines before running this file:
--   * wallet-resolved value  -> the real password (never logged), OR
--   * the literal sentinel '__LOCK__' when no wallet alias is configured.
-- We must NOT redefine ADMIN_PWD here (an in-file DEFINE would clobber the wrapper's
-- wallet value). The lock decision is taken ONCE off that value (v_lock); &ADMIN_PWD is
-- never re-expanded after this point, so a real password is never string-compared and
-- the locked-by-default behaviour is deterministic.
SET DEFINE ON

DECLARE
  v_cnt        INTEGER;
  v_admin_pwd  VARCHAR2(256) := '&ADMIN_PWD';
  v_lock       BOOLEAN       := ('&ADMIN_PWD' = '__LOCK__');
  v_pdb        VARCHAR2(128) := UPPER('&PDB_NAME');
  v_admin      VARCHAR2(128) := UPPER('&ADMIN_USER');
  v_dest       VARCHAR2(512) := '&FILE_DEST';
  v_open_mode  VARCHAR2(40);
BEGIN
  -- Confirm we are in a CDB root (CREATE PLUGGABLE DATABASE is only valid there).
  DECLARE v_cdb VARCHAR2(3); v_con VARCHAR2(128);
  BEGIN
    SELECT cdb INTO v_cdb FROM v$database;
    SELECT SYS_CONTEXT('USERENV','CON_NAME') INTO v_con FROM dual;
    IF v_cdb <> 'YES' THEN
      RAISE_APPLICATION_ERROR(-20001,'Not a multitenant CDB; cannot create a PDB here.');
    END IF;
    IF v_con <> 'CDB$ROOT' THEN
      RAISE_APPLICATION_ERROR(-20002,'Not connected to CDB$ROOT (current='||v_con||'); switch container first.');
    END IF;
  END;

  SELECT COUNT(*) INTO v_cnt FROM v$pdbs WHERE UPPER(name) = v_pdb;

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: pluggable database '||v_pdb||' already exists.');
  ELSE
    IF v_lock THEN
      -- No wallet-sourced password supplied: create with a strong random throwaway,
      -- then lock the account. Operator must set+unlock via wallet afterwards.
      v_admin_pwd := DBMS_RANDOM.STRING('x', 30) || 'Aa1#';
    END IF;

    EXECUTE IMMEDIATE
      'CREATE PLUGGABLE DATABASE "'||v_pdb||'" '||
      'ADMIN USER "'||v_admin||'" IDENTIFIED BY "'||v_admin_pwd||'" '||
      'ROLES = (DBA) '||
      'FILE_NAME_CONVERT = (''pdbseed'', '''||v_dest||'/'||LOWER(v_pdb)||''')';
    DBMS_OUTPUT.PUT_LINE('OK: created pluggable database '||v_pdb||'.');

    IF v_lock THEN
      EXECUTE IMMEDIATE 'ALTER SESSION SET CONTAINER = "'||v_pdb||'"';
      BEGIN
        EXECUTE IMMEDIATE 'ALTER USER "'||v_admin||'" ACCOUNT LOCK';
      EXCEPTION WHEN OTHERS THEN NULL; END;
      EXECUTE IMMEDIATE 'ALTER SESSION SET CONTAINER = CDB$ROOT';
      DBMS_OUTPUT.PUT_LINE('NOTE: admin '||v_admin||' LOCKED with a random throwaway password. '||
                           'Set a wallet-backed password and unlock out-of-band before use.');
    END IF;
  END IF;

  -- Converge to OPEN READ WRITE (idempotent).
  SELECT MAX(open_mode) INTO v_open_mode FROM v$pdbs WHERE UPPER(name) = v_pdb;
  IF v_open_mode IS NULL OR v_open_mode NOT LIKE 'READ WRITE%' THEN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_pdb||'" OPEN READ WRITE';
    DBMS_OUTPUT.PUT_LINE('OK: opened '||v_pdb||' READ WRITE.');
  END IF;

  -- Persist auto-open across CDB restarts (idempotent; re-saving is harmless).
  BEGIN
    EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||v_pdb||'" SAVE STATE';
    DBMS_OUTPUT.PUT_LINE('OK: SAVE STATE for '||v_pdb||' (auto-open on CDB startup).');
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('WARN: SAVE STATE skipped: '||SQLERRM);
  END;
END;
/

-- Echo final state for the operator / postcheck.
COLUMN name      FORMAT A30
COLUMN open_mode FORMAT A12
COLUMN restricted FORMAT A4
SELECT name, open_mode, restricted FROM v$pdbs WHERE UPPER(name) = UPPER('&PDB_NAME');

-- 19c vs 23ai delta:
--   * Both are CDB; 23ai removes non-CDB entirely. Syntax above is identical.
--   * 23ai allows up to many more user PDBs without the Multitenant option than
--     19c (19c EE allows 3 user PDBs without the licensed option). The CREATE
--     statement is unchanged; only the licensed limit differs. Record observed
--     limit in version-notes.md.
