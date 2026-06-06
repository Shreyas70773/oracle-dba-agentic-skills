-- TIER: T2 | REVERSIBLE | assign/clear a lockdown profile on a specific PDB
-- Run via: connect_db multitenant lockdown-assign "@sql/lockdown_assign.sql"
--          Connects to CDB$ROOT, then sets PDB_LOCKDOWN inside the target PDB
--          using ALTER SYSTEM ... CONTAINER = (named-PDB) via ALTER SESSION SET CONTAINER.
--
-- Caller DEFINEs before running:
--   DEFINE PDB_NAME  = <target pdb>
--   DEFINE PROFILE   = <lockdown profile name | NONE>   (NONE => clear assignment)
--
-- Behaviour (idempotent):
--   * Switches session into the named PDB (ALTER SESSION SET CONTAINER).
--   * If PDB_LOCKDOWN already equals the requested value -> NOOP.
--   * Else ALTER SYSTEM SET PDB_LOCKDOWN='<profile>' SCOPE=BOTH (or '' for NONE).
--
-- Reversible: set PROFILE=NONE (or back to the previous profile) to undo.
-- The dba_ai_conn user must be a common user able to ALTER SESSION SET CONTAINER
-- and ALTER SYSTEM in the PDB (granted out of band per site policy; never SYS).
-- Stable on 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

ALTER SESSION SET CONTAINER = "&PDB_NAME";

DECLARE
  v_target VARCHAR2(128) := CASE WHEN UPPER('&PROFILE') = 'NONE' THEN '' ELSE UPPER('&PROFILE') END;
  v_cur    VARCHAR2(128);
BEGIN
  SELECT value INTO v_cur FROM v$parameter WHERE name = 'pdb_lockdown';
  IF NVL(UPPER(v_cur),'') = NVL(v_target,'') THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: PDB_LOCKDOWN already = '''||v_cur||''' in this PDB.');
  ELSE
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET PDB_LOCKDOWN='''||v_target||''' SCOPE=BOTH';
    DBMS_OUTPUT.PUT_LINE('OK: PDB_LOCKDOWN set to '''||v_target||''' (was '''||v_cur||''').');
  END IF;
END;
/

COLUMN con_name FORMAT A20
COLUMN value    FORMAT A24
SELECT SYS_CONTEXT('USERENV','CON_NAME') AS con_name,
       (SELECT value FROM v$parameter WHERE name = 'pdb_lockdown') AS value
FROM   dual;
