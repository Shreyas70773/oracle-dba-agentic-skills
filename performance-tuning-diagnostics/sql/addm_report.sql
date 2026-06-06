-- addm_report.sql
-- TIER: T1 | OBSERVE | run/create an ADDM task over a snapshot range and print findings
-- Run via SQLcl saved connection dba_ai_conn:  @addm_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- ADDM ANALYSIS itself is read-only diagnostic advice; it CREATES a named advisor
-- task in the data dictionary (DBMS_ADDM) but performs NO change to the database
-- or application data. Diagnostics Pack required; read-only T1 report invoked on demand
-- by the operator via SQLcl MCP (no host wrapper).
--
-- Caller DEFINEs before running:
--   DEFINE BEGIN_SNAP = <begin snap id>   (required)
--   DEFINE END_SNAP   = <end snap id>     (required)
--   DEFINE ADDM_TASK  = <task name>       (optional; default ADDM_<begin>_<end>)
--
-- Idempotent: if a task of the same name already exists we reuse/reprint it
-- rather than erroring.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 1000
SET PAGESIZE 0
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LONG 2000000
SET LONGCHUNKSIZE 2000000
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

SET TERMOUT OFF
DEFINE ADDM_TASK = ADDM_&BEGIN_SNAP._&END_SNAP
SET TERMOUT ON

PROMPT === ADDM analysis : task=&ADDM_TASK snaps &BEGIN_SNAP..&END_SNAP ===

DECLARE
  v_task   VARCHAR2(128) := '&ADDM_TASK';
  v_cnt    INTEGER;
BEGIN
  -- Idempotency: only create the task if it does not already exist.
  SELECT COUNT(*) INTO v_cnt
  FROM   dba_advisor_tasks
  WHERE  task_name = v_task;

  IF v_cnt = 0 THEN
    -- DBMS_ADDM.ANALYZE_DB creates + executes a database-wide ADDM task for the
    -- snapshot range. Same API on 19c & 23ai. (For a single instance in RAC use
    -- ANALYZE_INST; ANALYZE_DB covers single_instance fine.)
    DBMS_ADDM.ANALYZE_DB(
      task_name      => v_task,
      begin_snapshot => &BEGIN_SNAP,
      end_snapshot   => &END_SNAP);
    DBMS_OUTPUT.PUT_LINE('OK: ADDM task '||v_task||' created and analyzed.');
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOOP: ADDM task '||v_task||' already exists; reprinting findings.');
  END IF;
END;
/

-- Stream the human-readable ADDM report (findings + recommendations).
SELECT DBMS_ADDM.GET_REPORT('&ADDM_TASK') FROM dual;

PROMPT === addm_report.sql complete ===
