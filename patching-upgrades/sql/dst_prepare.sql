-- dst_prepare.sql
-- TIER: T2 | REVERSIBLE | DBMS_DST PREPARE analysis: changes DST window state + populates sys.dst$ analysis tables; no application TSTZ data modified
-- Mechanism: sqlcl-mcp (run-sql via saved connection dba_ai_conn). No SYS/SYSTEM.
-- Driven by scripts/dst_prepare.sh / .ps1 (which enforces --dry-run default and
-- only invokes this on --execute). The PREPARE phase is REVERSIBLE: it merely
-- analyses which TIMESTAMP WITH TIME ZONE columns WOULD change under the target
-- DST version and records affected/error rows. It does NOT modify application data
-- and can be ended/re-run safely. The actual UPGRADE phase (which DOES rewrite
-- TSTZ data) is TIER 3 and lives in references/runbooks.md#dst-apply.
--
-- Expects DEFINE TARGET_DST=<n>  (the target DST version, e.g. 43). The wrapper
-- DEFINEs it from the highest version available in the ORACLE_HOME.
-- Runs on Oracle 19c AND 23ai, EE. Idempotent: ENDs any stale PREPARE first.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === DBMS_DST PREPARE (analysis only — TSTZ data is NOT modified) ===
DECLARE
  v_target  PLS_INTEGER := TO_NUMBER('&TARGET_DST');
  v_state   VARCHAR2(40);
  v_aff     PLS_INTEGER;
  v_err     PLS_INTEGER;
BEGIN
  SELECT property_value INTO v_state
  FROM   database_properties
  WHERE  property_name = 'DST_UPGRADE_STATE';

  -- Idempotency: if a previous PREPARE/UPGRADE window is open, end it cleanly so
  -- this run starts from a known state. END_* are safe no-ops if not in a window.
  IF v_state = 'PREPARE' THEN
    DBMS_OUTPUT.PUT_LINE('INFO: stale PREPARE window found; ending it before re-preparing.');
    DBMS_DST.END_PREPARE;
  ELSIF v_state = 'UPGRADE' THEN
    -- An UPGRADE window is a TIER-3 in-flight operation; do NOT silently end it.
    RAISE_APPLICATION_ERROR(-20001,
      'DST_UPGRADE_STATE=UPGRADE: an upgrade window is open. This T2 prepare step '||
      'refuses to touch it. See references/runbooks.md#dst-apply.');
  END IF;

  DBMS_OUTPUT.PUT_LINE('INFO: BEGIN_PREPARE to DST version ' || v_target);
  DBMS_DST.BEGIN_PREPARE(v_target);

  -- Re-create/refresh the analysis tables, then scan for affected + error rows.
  DBMS_DST.FIND_AFFECTED_TABLES(
    affected_tables => 'sys.dst$affected_tables',
    log_errors      => TRUE,
    log_errors_table=> 'sys.dst$error_table');

  SELECT COUNT(*) INTO v_aff FROM sys.dst$affected_tables;
  SELECT COUNT(*) INTO v_err FROM sys.dst$error_table;

  -- End the prepare window — analysis results persist in the tables above. The
  -- window itself is not left open (that would block other prepares).
  DBMS_DST.END_PREPARE;

  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_target_version=' || v_target);
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_affected_tables=' || v_aff);
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_error_rows=' || v_err);
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_prepare_verdict=' ||
    CASE WHEN v_err = 0 THEN 'READY' ELSE 'HAS_ERRORS' END);
END;
/

PROMPT === dst_prepare.sql complete ===
