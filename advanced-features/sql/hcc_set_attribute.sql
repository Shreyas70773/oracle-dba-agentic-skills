-- hcc_set_attribute.sql
-- TIER: T2 | REVERSIBLE | set the Hybrid Columnar Compression ATTRIBUTE on ONE table, idempotent
-- Run via SQLcl saved connection dba_ai_conn through the hcc_compression wrapper (--dry-run default).
-- This file ONLY sets the segment attribute (ALTER TABLE ... COLUMN STORE COMPRESS FOR ...).
-- It does NOT rewrite existing rows -- a bulk segment MOVE/redefinition to compress existing
-- data is structural/high-blast and lives in references/runbooks.md#hcc-bulk-move (TIER 3).
-- Setting the attribute affects only future direct-path loads; it is reversible (NOCOMPRESS).
--
-- HCC REQUIRES Oracle-engineered/qualified storage: Exadata, Exadata Cloud, ZFS Storage
-- Appliance, or Pure/qualified arrays. On unqualified storage the DDL succeeds as an
-- attribute but loads silently fall back to no HCC -- the wrapper's precheck warns on this.
-- Runs on Oracle 19c and 23ai, EE.
--
-- Required DEFINEs (wrapper validates):
--   DEFINE TGT_OWNER = SALES
--   DEFINE TGT_TABLE = FACT_ARCHIVE
--   DEFINE HCC_LEVEL = QUERY_HIGH   -- one of QUERY_LOW|QUERY_HIGH|ARCHIVE_LOW|ARCHIVE_HIGH

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table   VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_level   VARCHAR2(30)  := UPPER('&HCC_LEVEL');
  v_clause  VARCHAR2(64);
  v_compfor VARCHAR2(30);
  v_exists  NUMBER;
BEGIN
  -- Map the friendly level to its COMPRESS FOR clause + the DBA_TABLES.COMPRESS_FOR value.
  CASE v_level
    WHEN 'QUERY_LOW'    THEN v_clause := 'QUERY LOW';
    WHEN 'QUERY_HIGH'   THEN v_clause := 'QUERY HIGH';
    WHEN 'ARCHIVE_LOW'  THEN v_clause := 'ARCHIVE LOW';
    WHEN 'ARCHIVE_HIGH' THEN v_clause := 'ARCHIVE HIGH';
    ELSE RAISE_APPLICATION_ERROR(-20002,
      'KEYVAL outcome=fail reason=bad_hcc_level value='||v_level);
  END CASE;

  SELECT COUNT(*) INTO v_exists
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;
  IF v_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20001,
      'KEYVAL outcome=fail reason=table_not_found owner='||v_owner||' table='||v_table);
  END IF;

  SELECT NVL(compress_for,'NONE') INTO v_compfor
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;

  -- Idempotent guard: already the requested HCC level -> no-op.
  -- DBA_TABLES stores HCC levels as 'QUERY LOW','QUERY HIGH','ARCHIVE LOW','ARCHIVE HIGH'.
  IF v_compfor = v_clause THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_hcc owner='||v_owner
      ||' table='||v_table||' compress_for='||v_compfor);
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table
    ||'" COLUMN STORE COMPRESS FOR '||v_clause;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=hcc_attribute_set owner='||v_owner
    ||' table='||v_table||' compress_for='||v_clause
    ||' note=existing_rows_unchanged_use_runbook_hcc-bulk-move_to_rewrite');
END;
/

PROMPT === hcc_set_attribute.sql complete ===
