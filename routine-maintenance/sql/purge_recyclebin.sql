-- purge_recyclebin.sql
-- TIER: T2 | REVERSIBLE-BY-POLICY | PURGE DBA_RECYCLEBIN (reclaim dropped-object space)
-- Run via SQLcl saved connection dba_ai_conn:  DEFINE RB_SCOPE=user  then @purge_recyclebin.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- WHY THIS IS T2 (reversible / low-blast-radius), not T3: objects in the recyclebin
-- are ALREADY DROPPED. Purging only frees the space their dropped segments still
-- occupy; it cannot affect any live object. The only thing lost is the ability to
-- FLASHBACK ... TO BEFORE DROP those already-dropped objects. The agent must therefore
-- still run dry-run first (the wrapper enforces that) and the precheck reports exactly
-- what would be purged so a human can object before --execute.
--
-- Idempotent: an empty recyclebin makes PURGE a no-op (purged=0). Re-running is safe.
--
-- DEFINE RB_SCOPE   user | dba   (default user)
--   user = PURGE RECYCLEBIN  (current dba_ai_conn schema only — least blast radius)
--   dba  = PURGE DBA_RECYCLEBIN (ALL schemas; requires the elevated privilege; the
--          wrapper logs this wider scope). Per-object/tablespace purges are out of
--          scope here -> use a runbook if you need surgical control.

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE RB_SCOPE = user

PROMPT === Recyclebin BEFORE — DBA_RECYCLEBIN ===
SET HEADING OFF
SELECT 'KEYVAL recyclebin_objects_before=' || TO_CHAR(COUNT(*)) FROM dba_recyclebin;
SET HEADING ON

DECLARE
  v_scope  VARCHAR2(8) := LOWER('&&RB_SCOPE');
  v_before PLS_INTEGER;
  v_after  PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_before FROM dba_recyclebin;
  IF v_before = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL purged=0');
    DBMS_OUTPUT.PUT_LINE('Recyclebin empty; no-op.');
    RETURN;
  END IF;

  IF v_scope = 'dba' THEN
    EXECUTE IMMEDIATE 'PURGE DBA_RECYCLEBIN';
    DBMS_OUTPUT.PUT_LINE('Scope=dba (ALL schemas).');
  ELSE
    EXECUTE IMMEDIATE 'PURGE RECYCLEBIN';      -- current schema only
    DBMS_OUTPUT.PUT_LINE('Scope=user (current schema only).');
  END IF;

  SELECT COUNT(*) INTO v_after FROM dba_recyclebin;
  DBMS_OUTPUT.PUT_LINE('KEYVAL purged=' || TO_CHAR(v_before - v_after));
END;
/

PROMPT === Recyclebin AFTER (postcheck) — DBA_RECYCLEBIN ===
SET HEADING OFF
SELECT 'KEYVAL recyclebin_objects_after=' || TO_CHAR(COUNT(*)) FROM dba_recyclebin;
SET HEADING ON

PROMPT === purge_recyclebin.sql complete ===
