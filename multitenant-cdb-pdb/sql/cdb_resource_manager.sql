-- TIER: T2 | REVERSIBLE | configure a CDB resource plan (inter-PDB shares/limits)
-- Run via: connect_db multitenant cdb-resmgr "@sql/cdb_resource_manager.sql"
--          MUST run while connected to CDB$ROOT (the wrapper enforces con_name=CDB$ROOT).
--
-- Caller DEFINEs before running:
--   DEFINE PLAN_NAME = <cdb_plan_name>            (e.g. ODB_CDB_PLAN)
--   DEFINE PDB_SHARES= <pdb1:shares[,pdb2:shares...]>  (e.g. SALES:3,HR:1)
--   DEFINE ACTIVATE  = YES | NO                   (set RESOURCE_MANAGER_PLAN to this plan)
--
-- Behaviour (idempotent), uses a pending area + DBMS_RESOURCE_MANAGER:
--   * If the CDB plan already exists -> it is left in place and only the per-PDB
--     directives are reconciled (CREATE missing, UPDATE changed) -> effectively a NOOP
--     when nothing differs.
--   * Builds: CREATE_CDB_PLAN (if absent) + CREATE/UPDATE_CDB_PLAN_DIRECTIVE per PDB
--     (SHARES = relative CPU/parallel weighting). Validates + submits the pending area.
--   * ACTIVATE=YES sets ALTER SYSTEM SET RESOURCE_MANAGER_PLAN scoped BOTH.
--
-- Reversible: re-run with prior shares to restore; ACTIVATE=NO + ALTER SYSTEM SET
-- RESOURCE_MANAGER_PLAN='' (the wrapper exposes --deactivate) clears the active plan.
-- A CDB plan governs resources BETWEEN PDBs; intra-PDB plans are separate.
-- 19c and 23ai: DBMS_RESOURCE_MANAGER CDB API is identical. 23ai adds finer memory
-- directives; this script sets only the portable SHARES/UTILIZATION_LIMIT defaults.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_plan   VARCHAR2(128) := UPPER('&PLAN_NAME');
  v_spec   VARCHAR2(2000):= '&PDB_SHARES';
  v_exists INTEGER;
  v_pos    PLS_INTEGER;
  v_item   VARCHAR2(256);
  v_pdb    VARCHAR2(128);
  v_shares NUMBER;
  v_rest   VARCHAR2(2000) := v_spec;
  v_dir_cnt INTEGER;

  PROCEDURE upsert_directive(p_pdb VARCHAR2, p_shares NUMBER) IS
  BEGIN
    SELECT COUNT(*) INTO v_dir_cnt
    FROM   dba_cdb_rsrc_plan_directives
    WHERE  plan = v_plan AND UPPER(pluggable_database) = UPPER(p_pdb);
    IF v_dir_cnt = 0 THEN
      DBMS_RESOURCE_MANAGER.CREATE_CDB_PLAN_DIRECTIVE(
        plan => v_plan, pluggable_database => p_pdb, shares => p_shares);
      DBMS_OUTPUT.PUT_LINE('OK: created directive '||p_pdb||' shares='||p_shares);
    ELSE
      DBMS_RESOURCE_MANAGER.UPDATE_CDB_PLAN_DIRECTIVE(
        plan => v_plan, pluggable_database => p_pdb, new_shares => p_shares);
      DBMS_OUTPUT.PUT_LINE('OK: updated directive '||p_pdb||' shares='||p_shares);
    END IF;
  END;
BEGIN
  DBMS_RESOURCE_MANAGER.CLEAR_PENDING_AREA;
  DBMS_RESOURCE_MANAGER.CREATE_PENDING_AREA;

  SELECT COUNT(*) INTO v_exists FROM dba_cdb_rsrc_plans WHERE plan = v_plan;
  IF v_exists = 0 THEN
    DBMS_RESOURCE_MANAGER.CREATE_CDB_PLAN(
      plan => v_plan, comment => 'Managed by oracle-dba-multitenant-cdb-pdb');
    DBMS_OUTPUT.PUT_LINE('OK: created CDB plan '||v_plan);
  ELSE
    DBMS_OUTPUT.PUT_LINE('INFO: CDB plan '||v_plan||' exists; reconciling directives.');
  END IF;

  -- Parse PDB:shares CSV.
  LOOP
    EXIT WHEN v_rest IS NULL OR LENGTH(v_rest) = 0;
    v_pos := INSTR(v_rest, ',');
    IF v_pos = 0 THEN v_item := v_rest; v_rest := NULL;
    ELSE v_item := SUBSTR(v_rest, 1, v_pos - 1); v_rest := SUBSTR(v_rest, v_pos + 1);
    END IF;
    v_pos    := INSTR(v_item, ':');
    v_pdb    := TRIM(SUBSTR(v_item, 1, v_pos - 1));
    v_shares := TO_NUMBER(TRIM(SUBSTR(v_item, v_pos + 1)));
    upsert_directive(v_pdb, v_shares);
  END LOOP;

  DBMS_RESOURCE_MANAGER.VALIDATE_PENDING_AREA;
  DBMS_RESOURCE_MANAGER.SUBMIT_PENDING_AREA;
  DBMS_OUTPUT.PUT_LINE('OK: pending area validated + submitted for plan '||v_plan);

  IF UPPER('&ACTIVATE') = 'YES' THEN
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET RESOURCE_MANAGER_PLAN = '''||v_plan||''' SCOPE=BOTH';
    DBMS_OUTPUT.PUT_LINE('OK: activated CDB plan '||v_plan||' (RESOURCE_MANAGER_PLAN).');
  END IF;
EXCEPTION
  WHEN OTHERS THEN
    DBMS_RESOURCE_MANAGER.CLEAR_PENDING_AREA;
    RAISE;
END;
/

-- Echo the active plan + directives for the operator / postcheck.
COLUMN plan FORMAT A24
COLUMN pluggable_database FORMAT A24
COLUMN shares FORMAT 9999
SELECT plan, pluggable_database, shares, utilization_limit
FROM   dba_cdb_rsrc_plan_directives
WHERE  plan = UPPER('&PLAN_NAME')
ORDER  BY pluggable_database;

COLUMN value FORMAT A40
SELECT name, value FROM v$parameter WHERE name = 'resource_manager_plan';
