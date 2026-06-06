-- active_dg_disable.sql
-- TIER: T2 | REVERSIBLE | return physical standby to classic MOUNTED + Redo Apply
-- Run via SQLcl saved connection dba_ai_conn:  @active_dg_disable.sql
--
-- The exact reverse of active_dg_enable.sql. Returns an Active Data Guard standby
-- to the classic configuration: MOUNTED (not open) with managed recovery running.
-- IDEMPOTENT and REVERSIBLE:
--   * If already MOUNTED with MRP running and NOT open read only -> NOOP.
--   * Otherwise: cancel apply, close to MOUNT, restart managed recovery.
--
-- PRECONDITIONS (verified by the wrapper precheck): role is PHYSICAL STANDBY.
-- The wrapper enforces --execute. 19c & 23ai: identical statements.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  v_role  VARCHAR2(30);
  v_open  VARCHAR2(30);
  v_mrp   INTEGER;
BEGIN
  SELECT database_role, open_mode INTO v_role, v_open FROM v$database;
  SELECT COUNT(*) INTO v_mrp FROM v$managed_standby WHERE process = 'MRP0';

  IF v_role <> 'PHYSICAL STANDBY' THEN
    RAISE_APPLICATION_ERROR(-20002,
      'REFUSED: database_role='||v_role||' (expected PHYSICAL STANDBY).');
  END IF;

  -- Idempotent fast-path: already classic (mounted, not read only, apply running).
  IF v_open = 'MOUNTED' AND v_mrp > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: standby already MOUNTED with managed recovery running.');
    RETURN;
  END IF;

  -- 1) Cancel apply if running so we can close the database cleanly.
  IF v_mrp > 0 THEN
    DBMS_OUTPUT.PUT_LINE('STEP: cancelling managed recovery.');
    EXECUTE IMMEDIATE 'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL';
  END IF;

  -- 2) If open read only, close back to MOUNT.
  IF v_open LIKE 'READ ONLY%' THEN
    DBMS_OUTPUT.PUT_LINE('STEP: closing standby back to MOUNT.');
    EXECUTE IMMEDIATE 'ALTER DATABASE CLOSE';
  END IF;

  -- 3) Restart managed recovery (classic standby apply).
  DBMS_OUTPUT.PUT_LINE('STEP: restarting managed recovery (DISCONNECT).');
  EXECUTE IMMEDIATE
    'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE DISCONNECT FROM SESSION';

  DBMS_OUTPUT.PUT_LINE('OK: returned to classic standby (MOUNTED + managed recovery).');
END;
/

COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A24
SELECT db_unique_name, database_role, open_mode FROM v$database;
SELECT process, status FROM v$managed_standby WHERE process = 'MRP0';
