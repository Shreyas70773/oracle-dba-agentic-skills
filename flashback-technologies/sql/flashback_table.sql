-- flashback_table.sql
-- TIER: T2 | REVERSIBLE | FLASHBACK TABLE ... TO {SCN | TIMESTAMP | RESTORE POINT}
-- Run via: connect_db flashback fb-table "DEFINE ... @sql/flashback_table.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard). On-prem.
--
-- Rewinds the CONTENT of one table to a past point using UNDO, WITHOUT taking the whole
-- database back (unlike FLASHBACK DATABASE, which is T3). It is REVERSIBLE: you can flash
-- the table forward/back again to another point while the undo still exists, and the
-- wrapper takes a guarded restore-point-style anchor (current SCN logged) so the operator
-- can re-flashback. Still a T2 mutation -> wrapper enforces --execute.
--
-- Caller DEFINEs (wrapper sets from CLI flags; identifiers validated upstream):
--   DEFINE FB_OWNER  = <schema>
--   DEFINE FB_TABLE  = <table_name>
--   DEFINE FB_TARGET = <target clause>   -- exactly one of:
--                                        --   SCN 12345678
--                                        --   TIMESTAMP (SYSTIMESTAMP - INTERVAL '30' MINUTE)
--                                        --   RESTORE POINT before_batch
--
-- Preconditions enforced here AND by the wrapper precheck:
--   * Row movement MUST be enabled (FLASHBACK TABLE relies on it). This script enables it
--     if missing (ALTER TABLE ... ENABLE ROW MOVEMENT) and records that it did so.
--   * The target point must still be inside UNDO retention (or FDA) — if not, Oracle raises
--     ORA-01555 / ORA-08180 and the wrapper postcheck/return surfaces the failure.
-- Idempotency: flashing a table that is already at the requested content is harmless (rows
-- simply re-applied to the same state); the script prints whether row movement was newly
-- enabled vs already on, so a re-run is a clean no-op on the structural change.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE

-- Capture the pre-flashback SCN so the operator can reverse the operation if needed.
SELECT 'KEYVAL pre_flashback_scn=' || TO_CHAR(current_scn) AS info FROM v$database;

DECLARE
  v_owner  VARCHAR2(128) := UPPER('&FB_OWNER');
  v_table  VARCHAR2(128) := UPPER('&FB_TABLE');
  v_rowmov VARCHAR2(8);
  v_exists INTEGER;
BEGIN
  -- Guard: table must exist.
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_table;
  IF v_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20010,'FAIL: table '||v_owner||'.'||v_table||' not found.');
  END IF;

  -- Ensure ROW MOVEMENT is enabled (required for FLASHBACK TABLE). Idempotent.
  SELECT row_movement INTO v_rowmov
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_table;

  IF v_rowmov = 'ENABLED' THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: row movement already ENABLED on '||v_owner||'.'||v_table||'.');
  ELSE
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" ENABLE ROW MOVEMENT';
    DBMS_OUTPUT.PUT_LINE('OK: enabled row movement on '||v_owner||'.'||v_table||'.');
  END IF;

  -- Perform the flashback. FB_TARGET carries the full target clause (SCN/TIMESTAMP/RESTORE POINT).
  EXECUTE IMMEDIATE
    'FLASHBACK TABLE "'||v_owner||'"."'||v_table||'" TO &FB_TARGET';
  DBMS_OUTPUT.PUT_LINE('OK: flashed '||v_owner||'.'||v_table||' TO &FB_TARGET');
END;
/

PROMPT
PROMPT === Post-flashback row sample (verify content is at the expected point) ===
SET HEADING ON
SELECT * FROM "&FB_OWNER"."&FB_TABLE" FETCH FIRST 20 ROWS ONLY;

PROMPT === flashback_table.sql complete ===
