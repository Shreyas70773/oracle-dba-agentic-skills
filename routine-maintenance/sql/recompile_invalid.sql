-- recompile_invalid.sql
-- TIER: T2 | REVERSIBLE | recompile INVALID objects (UTL_RECOMP, the utlrp engine)
-- Run via SQLcl saved connection dba_ai_conn:  DEFINE RECOMP_DEGREE=4 then @recompile_invalid.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- Reversible/low-blast-radius: recompilation only re-derives object code from the
-- already-stored source; it never changes data and a still-invalid object can simply
-- be recompiled again. We use the supported UTL_RECOMP package (the same engine the
-- $ORACLE_HOME/rdbms/admin/utlrp.sql wrapper drives) so no SYSDBA / @?/ file path is
-- needed and it runs cleanly over the dba_ai_conn MCP connection.
--
-- Idempotent: if there are no INVALID objects, UTL_RECOMP.RECOMP_PARALLEL is a no-op
-- and the post-count stays 0. Re-running never double-applies.
--
-- DEFINE RECOMP_DEGREE  parallel degree for recompilation (default 0 = serial/auto).

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE RECOMP_DEGREE = 0

PROMPT === Invalid objects BEFORE recompile ===
SET HEADING OFF
SELECT 'KEYVAL invalid_before=' || TO_CHAR(COUNT(*)) FROM dba_objects WHERE status='INVALID';
SET HEADING ON

DECLARE
  v_before PLS_INTEGER;
  v_after  PLS_INTEGER;
  v_degree PLS_INTEGER := TO_NUMBER('&&RECOMP_DEGREE');
BEGIN
  SELECT COUNT(*) INTO v_before FROM dba_objects WHERE status = 'INVALID';

  IF v_before = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL recompiled=0');
    DBMS_OUTPUT.PUT_LINE('No INVALID objects; recompile is a no-op.');
  ELSE
    -- UTL_RECOMP.RECOMP_PARALLEL(threads, schema NULL=all). The utlrp.sql wrapper
    -- calls exactly this. Safe, supported, dependency-ordered recompilation.
    UTL_RECOMP.RECOMP_PARALLEL(threads => v_degree);
    SELECT COUNT(*) INTO v_after FROM dba_objects WHERE status = 'INVALID';
    DBMS_OUTPUT.PUT_LINE('KEYVAL recompiled=' || TO_CHAR(v_before - v_after));
  END IF;
END;
/

PROMPT === Invalid objects AFTER recompile (postcheck) ===
SET HEADING OFF
SELECT 'KEYVAL invalid_after=' || TO_CHAR(COUNT(*)) FROM dba_objects WHERE status='INVALID';
SET HEADING ON

PROMPT === Still-invalid objects (investigate manually if any) — DBA_OBJECTS ===
COLUMN owner       FORMAT A24
COLUMN object_name FORMAT A30
COLUMN object_type FORMAT A18
SELECT owner, object_name, object_type
FROM   dba_objects
WHERE  status = 'INVALID'
ORDER  BY owner, object_type, object_name
FETCH FIRST 50 ROWS ONLY;

PROMPT === recompile_invalid.sql complete ===
