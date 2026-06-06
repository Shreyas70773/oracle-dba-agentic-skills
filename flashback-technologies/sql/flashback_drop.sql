-- flashback_drop.sql
-- TIER: T2 | REVERSIBLE | FLASHBACK TABLE ... TO BEFORE DROP (recyclebin restore)
-- Run via: connect_db flashback fb-drop "DEFINE ... @sql/flashback_drop.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem.
--
-- Restores a table dropped with DROP TABLE (and still in the recyclebin) back to a live
-- object. Low blast radius and reversible (you can DROP it again), so this is T2; the
-- wrapper enforces --execute.
--
-- Caller DEFINEs (wrapper validates identifiers upstream):
--   DEFINE FB_OWNER   = <schema>          -- owner the object was dropped from (the connection's schema by default)
--   DEFINE FB_TABLE   = <original_name>   -- ORIGINAL table name to undrop
--   DEFINE FB_RENAME  = <new_name|NONE>   -- optional RENAME TO target; NONE = restore under original name
--
-- Idempotency:
--   * If a LIVE table with the original/target name already exists AND nothing matching is
--     in the recyclebin -> NOOP (already restored). Exit 0.
--   * If multiple recyclebin versions exist, Oracle's TO BEFORE DROP restores the MOST
--     RECENTLY dropped by default; the list (recyclebin_list.sql) shows all versions.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&FB_OWNER');
  v_orig    VARCHAR2(128) := UPPER('&FB_TABLE');
  v_rename  VARCHAR2(128) := UPPER('&FB_RENAME');
  v_target  VARCHAR2(128);
  v_in_bin  INTEGER;
  v_live    INTEGER;
BEGIN
  v_target := CASE WHEN v_rename IN ('NONE','') THEN v_orig ELSE v_rename END;

  -- Is a matching dropped object available to undrop?
  SELECT COUNT(*) INTO v_in_bin
  FROM   dba_recyclebin
  WHERE  owner = v_owner AND UPPER(original_name) = v_orig AND type = 'TABLE';

  -- Does the (target) name already exist live?
  SELECT COUNT(*) INTO v_live
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_target;

  IF v_in_bin = 0 AND v_live > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: '||v_owner||'.'||v_target||' already live and nothing matching in recyclebin.');
    RETURN;
  END IF;

  IF v_in_bin = 0 AND v_live = 0 THEN
    RAISE_APPLICATION_ERROR(-20020,
      'FAIL: '||v_owner||'.'||v_orig||' is neither live nor in the recyclebin (purged or never dropped).');
  END IF;

  -- Restore. RENAME TO is appended only when a new name was requested.
  IF v_rename IN ('NONE','') THEN
    EXECUTE IMMEDIATE 'FLASHBACK TABLE "'||v_owner||'"."'||v_orig||'" TO BEFORE DROP';
    DBMS_OUTPUT.PUT_LINE('OK: undropped '||v_owner||'.'||v_orig||' (restored under original name).');
  ELSE
    EXECUTE IMMEDIATE
      'FLASHBACK TABLE "'||v_owner||'"."'||v_orig||'" TO BEFORE DROP RENAME TO "'||v_rename||'"';
    DBMS_OUTPUT.PUT_LINE('OK: undropped '||v_owner||'.'||v_orig||' RENAME TO '||v_rename||'.');
  END IF;
END;
/

PROMPT
PROMPT === Verify the object is now live (DBA_TABLES) ===
SET HEADING ON
COLUMN owner      FORMAT A18
COLUMN table_name FORMAT A30
SELECT owner, table_name, num_rows, last_analyzed
FROM   dba_tables
WHERE  owner = UPPER('&FB_OWNER')
  AND  table_name = CASE WHEN UPPER('&FB_RENAME') IN ('NONE','') THEN UPPER('&FB_TABLE') ELSE UPPER('&FB_RENAME') END;

PROMPT === Reminder: indexes/constraints come back with recyclebin-generated (BIN$) names; ===
PROMPT ===           rename them afterwards if your standards require canonical names.        ===
PROMPT === flashback_drop.sql complete ===
