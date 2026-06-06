-- shutdown_readiness.sql
-- TIER: T1 | OBSERVE | read-only precheck guard for orderly shutdown/parking
-- Run via SQLcl saved connection dba_ai_conn:  @shutdown_readiness.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- This is used as a PRECHECK by the park_database wrapper. It RAISES (exits FAILURE)
-- when it is UNSAFE to shut a primary down cleanly without coordination, so the
-- wrapper's precheck fails closed:
--   * database is OPEN as PRIMARY with shipping standbys still configured
--     (shutting the primary without coordinating DG can strand the standby) AND
--   * an excessive number of active USER sessions are still connected.
-- Pure shutdown is reversible, so this is intentionally a light guard: it never
-- blocks a quiet single-instance DB; it forces operator attention for DG/busy DBs.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_role        v$database.database_role%TYPE;
  v_open_mode   v$database.open_mode%TYPE;
  v_user_sess   PLS_INTEGER;
  v_standbys    PLS_INTEGER;
  -- Threshold of active user sessions above which we demand operator awareness.
  c_sess_limit  CONSTANT PLS_INTEGER := 5;
BEGIN
  SELECT database_role, open_mode INTO v_role, v_open_mode FROM v$database;
  SELECT COUNT(*) INTO v_user_sess FROM v$session WHERE type = 'USER';
  SELECT COUNT(*) INTO v_standbys  FROM v$archive_dest WHERE target = 'STANDBY' AND status = 'VALID';

  DBMS_OUTPUT.PUT_LINE('KEYVAL database_role=' || v_role);
  DBMS_OUTPUT.PUT_LINE('KEYVAL open_mode=' || REPLACE(v_open_mode,' ','_'));
  DBMS_OUTPUT.PUT_LINE('KEYVAL active_user_sessions=' || v_user_sess);
  DBMS_OUTPUT.PUT_LINE('KEYVAL valid_standby_dests=' || v_standbys);

  IF v_role = 'PRIMARY' AND v_standbys > 0 AND v_user_sess > c_sess_limit THEN
    DBMS_OUTPUT.PUT_LINE('READINESS=BLOCKED reason=primary_with_standbys_and_active_sessions');
    RAISE_APPLICATION_ERROR(-20001,
      'Shutdown readiness FAILED: PRIMARY with ' || v_standbys ||
      ' valid standby destination(s) and ' || v_user_sess ||
      ' active user sessions. Coordinate Data Guard and drain sessions first ' ||
      '(see references/runbooks.md#decommission).');
  END IF;

  DBMS_OUTPUT.PUT_LINE('READINESS=OK');
END;
/

PROMPT === shutdown_readiness.sql complete ===
