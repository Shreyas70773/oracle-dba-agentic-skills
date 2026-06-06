-- inmemory_object.sql
-- TIER: T2 | REVERSIBLE | set/clear the per-object INMEMORY attribute on ONE table, idempotent
-- Run via SQLcl saved connection dba_ai_conn through the inmemory_object wrapper (--dry-run default).
-- This sets ONLY the segment INMEMORY attribute + priority/compression. It does NOT change
-- INMEMORY_SIZE / SGA -- that needs an instance restart and is TIER 3 (references/runbooks.md#inmemory-pool).
-- Marking a table INMEMORY is fully reversible (NO INMEMORY) and does not block DML.
-- PRECONDITION: the wrapper precheck verifies INMEMORY_SIZE > 0 (the IM column store exists);
-- with no IM pool the attribute is accepted but the object is never populated.
-- Runs on Oracle 19c and 23ai, EE.
--
-- Required DEFINEs (wrapper validates):
--   DEFINE TGT_OWNER  = SALES
--   DEFINE TGT_TABLE  = FACT_SALES
--   DEFINE IM_ACTION  = ENABLE              -- ENABLE | DISABLE
--   DEFINE IM_LEVEL   = MEMCOMPRESS_QUERY   -- MEMCOMPRESS_DML|QUERY|QUERY_HIGH|CAPACITY_LOW|CAPACITY_HIGH
--   DEFINE IM_PRIORITY = NONE               -- NONE|LOW|MEDIUM|HIGH|CRITICAL (population priority)

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner    VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table    VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_action   VARCHAR2(10)  := UPPER('&IM_ACTION');
  v_level    VARCHAR2(30)  := UPPER('&IM_LEVEL');
  v_priority VARCHAR2(12)  := UPPER('&IM_PRIORITY');
  v_clause   VARCHAR2(64);
  v_cur_im   VARCHAR2(8);
  v_exists   NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;
  IF v_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20001,
      'KEYVAL outcome=fail reason=table_not_found owner='||v_owner||' table='||v_table);
  END IF;

  SELECT NVL(inmemory,'DISABLED') INTO v_cur_im
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;

  IF v_action = 'DISABLE' THEN
    IF v_cur_im = 'DISABLED' THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_no_inmemory owner='
        ||v_owner||' table='||v_table);
      RETURN;
    END IF;
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" NO INMEMORY';
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=inmemory_disabled owner='
      ||v_owner||' table='||v_table);
    RETURN;
  END IF;

  -- ENABLE path
  IF v_cur_im = 'ENABLED' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_inmemory owner='
      ||v_owner||' table='||v_table||' note=re-run_with_DISABLE_first_to_change_level');
    RETURN;
  END IF;

  CASE v_level
    WHEN 'MEMCOMPRESS_DML'        THEN v_clause := 'MEMCOMPRESS FOR DML';
    WHEN 'MEMCOMPRESS_QUERY'      THEN v_clause := 'MEMCOMPRESS FOR QUERY';
    WHEN 'MEMCOMPRESS_QUERY_HIGH' THEN v_clause := 'MEMCOMPRESS FOR QUERY HIGH';
    WHEN 'MEMCOMPRESS_CAPACITY_LOW'  THEN v_clause := 'MEMCOMPRESS FOR CAPACITY LOW';
    WHEN 'MEMCOMPRESS_CAPACITY_HIGH' THEN v_clause := 'MEMCOMPRESS FOR CAPACITY HIGH';
    WHEN 'QUERY'                  THEN v_clause := 'MEMCOMPRESS FOR QUERY';
    WHEN 'QUERY_HIGH'             THEN v_clause := 'MEMCOMPRESS FOR QUERY HIGH';
    WHEN 'CAPACITY_LOW'           THEN v_clause := 'MEMCOMPRESS FOR CAPACITY LOW';
    WHEN 'CAPACITY_HIGH'          THEN v_clause := 'MEMCOMPRESS FOR CAPACITY HIGH';
    ELSE RAISE_APPLICATION_ERROR(-20003,
      'KEYVAL outcome=fail reason=bad_im_level value='||v_level);
  END CASE;

  IF v_priority NOT IN ('NONE','LOW','MEDIUM','HIGH','CRITICAL') THEN
    RAISE_APPLICATION_ERROR(-20004,
      'KEYVAL outcome=fail reason=bad_im_priority value='||v_priority);
  END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table
    ||'" INMEMORY '||v_clause||' PRIORITY '||v_priority;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=inmemory_enabled owner='||v_owner
    ||' table='||v_table||' level='||v_clause||' priority='||v_priority);
END;
/

PROMPT === inmemory_object.sql complete ===
