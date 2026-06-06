-- TIER: T2 | REVERSIBLE | open or close a PDB (idempotent)
-- Run via: connect_db multitenant pdb-open "@sql/pdb_open_close.sql"
--          (SQLcl MCP run-sql on dba_ai_conn, wallet-backed)
--
-- Caller DEFINEs before running:
--   DEFINE PDB_NAME   = <pluggable_database_name | ALL>
--   DEFINE PDB_ACTION = OPEN | CLOSE
--   DEFINE OPEN_MODE  = READ WRITE | READ ONLY | UPGRADE      (only for OPEN)
--   DEFINE CLOSE_MODE = IMMEDIATE | NORMAL                    (only for CLOSE)
--   DEFINE FORCE_OPEN = FORCE | <empty>                       (re-open to change mode)
--
-- Behaviour (idempotent):
--   OPEN  : if PDB already in the requested open_mode -> NOOP. Else ALTER PLUGGABLE
--           DATABASE <name> OPEN <mode> [FORCE]. FORCE is needed only to switch an
--           already-open PDB to a different mode (e.g. RW -> RO) without closing first.
--   CLOSE : if PDB already MOUNTED -> NOOP. Else ALTER PLUGGABLE DATABASE <name>
--           CLOSE [IMMEDIATE].
--
-- Reversible: OPEN <-> CLOSE are mutual inverses. Does NOT persist the state across
-- CDB restart (use pdb_save_state.sql for that). Stable on 19c and 23ai.
-- NOTE: opening into READ WRITE replays redo; an open with unresolved
-- PDB_PLUG_IN_VIOLATIONS may open RESTRICTED — the wrapper postcheck verifies mode.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_pdb    VARCHAR2(128) := UPPER('&PDB_NAME');
  v_action VARCHAR2(16)  := UPPER('&PDB_ACTION');
  v_open   VARCHAR2(32)  := UPPER('&OPEN_MODE');
  v_close  VARCHAR2(16)  := UPPER('&CLOSE_MODE');
  v_force  VARCHAR2(8)   := UPPER('&FORCE_OPEN');
  v_cur    VARCHAR2(16);
  v_target VARCHAR2(16);
  v_sql    VARCHAR2(400);

  PROCEDURE act(p_name VARCHAR2) IS
    v_mode VARCHAR2(16);
  BEGIN
    SELECT open_mode INTO v_mode FROM v$pdbs WHERE name = p_name;
    IF v_action = 'OPEN' THEN
      -- Map the requested open mode to the value V$PDBS.OPEN_MODE reports.
      -- UPGRADE/MIGRATE opens show as 'MIGRATE'; READ ONLY -> 'READ ONLY';
      -- everything else (incl. plain READ WRITE) -> 'READ WRITE'.
      v_target := CASE
                    WHEN v_open LIKE 'READ ONLY%'              THEN 'READ ONLY'
                    WHEN v_open LIKE '%UPGRADE%'
                      OR v_open LIKE '%MIGRATE%'                THEN 'MIGRATE'
                    ELSE 'READ WRITE'
                  END;
      IF v_mode = v_target AND v_force IS NULL THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||p_name||' already '||v_mode||'.');
        RETURN;
      END IF;
      v_sql := 'ALTER PLUGGABLE DATABASE "'||p_name||'" OPEN '||v_open
               ||CASE WHEN v_force = 'FORCE' THEN ' FORCE' ELSE '' END;
      EXECUTE IMMEDIATE v_sql;
      DBMS_OUTPUT.PUT_LINE('OK: '||v_sql);
    ELSE -- CLOSE
      IF v_mode = 'MOUNTED' THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: PDB '||p_name||' already MOUNTED (closed).');
        RETURN;
      END IF;
      v_sql := 'ALTER PLUGGABLE DATABASE "'||p_name||'" CLOSE'
               ||CASE WHEN v_close = 'IMMEDIATE' THEN ' IMMEDIATE' ELSE '' END;
      EXECUTE IMMEDIATE v_sql;
      DBMS_OUTPUT.PUT_LINE('OK: '||v_sql);
    END IF;
  END act;
BEGIN
  IF v_action NOT IN ('OPEN','CLOSE') THEN
    RAISE_APPLICATION_ERROR(-20001, 'PDB_ACTION must be OPEN or CLOSE');
  END IF;

  IF v_pdb = 'ALL' THEN
    -- Apply to every non-seed user PDB (never touch PDB$SEED or CDB$ROOT here).
    FOR r IN (SELECT name FROM v$pdbs WHERE name NOT IN ('PDB$SEED') AND con_id > 2) LOOP
      act(r.name);
    END LOOP;
  ELSE
    act(v_pdb);
  END IF;
END;
/

-- Echo resulting open mode for the operator / postcheck.
COLUMN name FORMAT A24
COLUMN open_mode FORMAT A12
COLUMN restricted FORMAT A4
SELECT name, open_mode, restricted
FROM   v$pdbs
WHERE  ('&PDB_NAME' = 'ALL' AND con_id > 2 AND name <> 'PDB$SEED')
   OR  name = UPPER('&PDB_NAME')
ORDER  BY con_id;
