-- active_dg_enable.sql
-- TIER: T2 | REVERSIBLE | open physical standby READ ONLY WITH APPLY (Active Data Guard)
-- Run via SQLcl saved connection dba_ai_conn:  @active_dg_enable.sql
--
-- Active Data Guard = a physical standby OPEN READ ONLY while Redo Apply (MRP)
-- continues (real-time query). This script is IDEMPOTENT and REVERSIBLE:
--   * If already OPEN READ ONLY WITH APPLY -> NOOP.
--   * Otherwise: stop apply if running, OPEN READ ONLY, then (re)start real-time apply.
-- Reverse with active_dg_disable.sql (returns to MOUNTED + apply, classic standby).
--
-- PRECONDITIONS (verified by the wrapper precheck, not re-proven here):
--   * This database's role is PHYSICAL STANDBY (NOT primary). Guarded below too.
--   * The wrapper enforces --execute (dry-run default) before this runs.
--   * Active Data Guard is a licensed EE option — the wrapper notes the licensing gate.
--
-- 19c & 23ai: identical statements. The connection user (dba_ai_conn) must hold
-- ALTER DATABASE / managed-recovery privilege; SYSDBA is NOT required for these
-- statements when the privilege is granted to the connection per site policy.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  v_role      VARCHAR2(30);
  v_open      VARCHAR2(30);
  v_mrp       INTEGER;
BEGIN
  SELECT database_role, open_mode INTO v_role, v_open FROM v$database;
  SELECT COUNT(*) INTO v_mrp FROM v$managed_standby WHERE process = 'MRP0';

  IF v_role <> 'PHYSICAL STANDBY' THEN
    RAISE_APPLICATION_ERROR(-20001,
      'REFUSED: database_role='||v_role||' (expected PHYSICAL STANDBY). '||
      'active_dg_enable only runs on a physical standby.');
  END IF;

  -- Idempotent fast-path: already an ADG (read only + apply running).
  IF v_open = 'READ ONLY WITH APPLY' THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: standby already OPEN READ ONLY WITH APPLY (Active Data Guard active).');
    RETURN;
  END IF;

  -- 1) Cancel managed recovery if it is running, so we can change open mode cleanly.
  IF v_mrp > 0 THEN
    DBMS_OUTPUT.PUT_LINE('STEP: cancelling managed recovery before changing open mode.');
    EXECUTE IMMEDIATE 'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE CANCEL';
  END IF;

  -- 2) Open READ ONLY if currently MOUNTED (or otherwise not open read only).
  IF v_open <> 'READ ONLY' THEN
    DBMS_OUTPUT.PUT_LINE('STEP: opening standby READ ONLY.');
    EXECUTE IMMEDIATE 'ALTER DATABASE OPEN READ ONLY';
  END IF;

  -- 3) (Re)start real-time apply while open (this is what makes it "Active" DG).
  DBMS_OUTPUT.PUT_LINE('STEP: starting real-time redo apply (USING CURRENT LOGFILE, DISCONNECT).');
  EXECUTE IMMEDIATE
    'ALTER DATABASE RECOVER MANAGED STANDBY DATABASE USING CURRENT LOGFILE DISCONNECT FROM SESSION';

  DBMS_OUTPUT.PUT_LINE('OK: Active Data Guard enabled (OPEN READ ONLY + real-time apply).');
END;
/

-- Echo resulting state for the operator / postcheck.
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A24
SELECT db_unique_name, database_role, open_mode FROM v$database;
SELECT process, status FROM v$managed_standby WHERE process = 'MRP0';
