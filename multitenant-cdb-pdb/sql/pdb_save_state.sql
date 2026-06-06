-- TIER: T2 | REVERSIBLE | persist (or discard) a PDB open-mode across CDB restart
-- Run via: connect_db multitenant pdb-save-state "@sql/pdb_save_state.sql"
--
-- Caller DEFINEs before running:
--   DEFINE PDB_NAME    = <pluggable_database_name | ALL>
--   DEFINE STATE_ACTION= SAVE | DISCARD
--
-- Behaviour (idempotent), reads DBA_PDB_SAVED_STATES first:
--   SAVE    : if a saved state already exists for the PDB -> NOOP. Else
--             ALTER PLUGGABLE DATABASE <name> SAVE STATE.  After this the PDB's
--             CURRENT open mode is automatically restored when the CDB restarts.
--   DISCARD : if no saved state exists -> NOOP. Else
--             ALTER PLUGGABLE DATABASE <name> DISCARD STATE.  PDB then returns to
--             default behaviour (stays MOUNTED on CDB restart).
--
-- Reversible: SAVE STATE <-> DISCARD STATE are mutual inverses. SAVE STATE captures
-- whatever the PDB's mode is NOW, so the wrapper opens the PDB to the desired mode
-- FIRST (pdb_open_close.sql) then calls this. Stable on 19c and 23ai.
-- (On Data Guard the saved state on the primary is what the standby honours after
--  role transition; run on the primary.)

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_pdb    VARCHAR2(128) := UPPER('&PDB_NAME');
  v_action VARCHAR2(16)  := UPPER('&STATE_ACTION');

  PROCEDURE act(p_name VARCHAR2) IS
    v_cnt INTEGER;
  BEGIN
    SELECT COUNT(*) INTO v_cnt
    FROM   dba_pdb_saved_states s
    JOIN   v$pdbs p ON p.con_id = s.con_id
    WHERE  p.name = p_name;

    IF v_action = 'SAVE' THEN
      IF v_cnt > 0 THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||p_name||' already has a saved state.');
      ELSE
        EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||p_name||'" SAVE STATE';
        DBMS_OUTPUT.PUT_LINE('OK: saved open-mode state for PDB '||p_name||'.');
      END IF;
    ELSIF v_action = 'DISCARD' THEN
      IF v_cnt = 0 THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||p_name||' has no saved state to discard.');
      ELSE
        EXECUTE IMMEDIATE 'ALTER PLUGGABLE DATABASE "'||p_name||'" DISCARD STATE';
        DBMS_OUTPUT.PUT_LINE('OK: discarded saved state for PDB '||p_name||'.');
      END IF;
    ELSE
      RAISE_APPLICATION_ERROR(-20002, 'STATE_ACTION must be SAVE or DISCARD');
    END IF;
  END act;
BEGIN
  IF v_pdb = 'ALL' THEN
    FOR r IN (SELECT name FROM v$pdbs WHERE name <> 'PDB$SEED' AND con_id > 2) LOOP
      act(r.name);
    END LOOP;
  ELSE
    act(v_pdb);
  END IF;
END;
/

-- Echo saved-state inventory for the operator / postcheck.
COLUMN con_name   FORMAT A24
COLUMN state      FORMAT A12
COLUMN instance_name FORMAT A16
SELECT p.name AS con_name, s.state, s.instance_name
FROM   v$pdbs p
LEFT JOIN dba_pdb_saved_states s ON s.con_id = p.con_id
WHERE  ('&PDB_NAME' = 'ALL' AND p.con_id > 2 AND p.name <> 'PDB$SEED')
   OR  p.name = UPPER('&PDB_NAME')
ORDER  BY p.con_id;
