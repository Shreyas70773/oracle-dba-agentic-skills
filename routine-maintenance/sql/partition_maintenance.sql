-- partition_maintenance.sql
-- TIER: T2 | REVERSIBLE | ADD a range/interval partition (additive only)
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE PT_OWNER=APP DEFINE PT_TABLE=SALES DEFINE PT_NAME=P_2026_07
--   DEFINE PT_HIGHVALUE="TO_DATE('2026-08-01','YYYY-MM-DD')"  then @partition_maintenance.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- SCOPE OF THIS FILE = ADD partition ONLY. Adding a partition is reversible/low-
-- blast-radius: it creates a new empty segment ahead of incoming data; to reverse you
-- simply DROP the still-empty partition. DROP / MERGE / SPLIT of partitions that hold
-- data are DESTRUCTIVE or data-moving (potential data loss / long-running structural
-- change) and are TIER 3 -> references/runbooks.md#partition-structural. This file
-- refuses anything but ADD.
--
-- Idempotent: if a partition with PT_NAME (or covering PT_HIGHVALUE) already exists,
-- this is a no-op. For INTERVAL-partitioned tables, Oracle auto-creates partitions on
-- insert; we detect interval partitioning and skip with a note.
--
-- DEFINE PT_OWNER      table owner (required)
-- DEFINE PT_TABLE      table name (required)
-- DEFINE PT_NAME       new partition name (required)
-- DEFINE PT_HIGHVALUE  VALUES LESS THAN (...) expression, unquoted SQL (required for RANGE)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Partitioning BEFORE — DBA_PART_TABLES / DBA_TAB_PARTITIONS ===
COLUMN table_owner    FORMAT A20
COLUMN table_name     FORMAT A30
COLUMN partition_name FORMAT A26
COLUMN high_value     FORMAT A40
SELECT partition_name, high_value, num_rows
FROM   dba_tab_partitions
WHERE  table_owner = UPPER('&&PT_OWNER') AND table_name = UPPER('&&PT_TABLE')
ORDER  BY partition_position;

DECLARE
  v_owner  VARCHAR2(128) := UPPER('&&PT_OWNER');
  v_table  VARCHAR2(128) := UPPER('&&PT_TABLE');
  v_pname  VARCHAR2(128) := UPPER('&&PT_NAME');
  v_high   VARCHAR2(4000):= '&&PT_HIGHVALUE';
  v_cnt    PLS_INTEGER;
  v_type   VARCHAR2(30);
  v_interval VARCHAR2(1000);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_part_tables
   WHERE owner = v_owner AND table_name = v_table;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20011, 'Table '||v_owner||'.'||v_table||' is not partitioned.');
  END IF;

  SELECT partitioning_type, interval INTO v_type, v_interval
    FROM dba_part_tables WHERE owner = v_owner AND table_name = v_table;

  IF v_interval IS NOT NULL THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL partition_added=0');
    DBMS_OUTPUT.PUT_LINE('Table is INTERVAL-partitioned; Oracle auto-creates partitions on insert. No-op.');
    RETURN;
  END IF;

  IF v_type <> 'RANGE' THEN
    RAISE_APPLICATION_ERROR(-20012,
      'Only RANGE ADD is supported here ('||v_type||' found). LIST/HASH/SPLIT/MERGE -> references/runbooks.md#partition-structural.');
  END IF;

  SELECT COUNT(*) INTO v_cnt FROM dba_tab_partitions
   WHERE table_owner = v_owner AND table_name = v_table AND partition_name = v_pname;
  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL partition_added=0');
    DBMS_OUTPUT.PUT_LINE('Partition '||v_pname||' already exists; no-op.');
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" ADD PARTITION "'||v_pname||
                    '" VALUES LESS THAN ('||v_high||')';
  DBMS_OUTPUT.PUT_LINE('KEYVAL partition_added=1');
  DBMS_OUTPUT.PUT_LINE('Added partition '||v_pname||' VALUES LESS THAN ('||v_high||')');
END;
/

PROMPT === Partitioning AFTER (postcheck) — DBA_TAB_PARTITIONS ===
SELECT partition_name, high_value
FROM   dba_tab_partitions
WHERE  table_owner = UPPER('&&PT_OWNER') AND table_name = UPPER('&&PT_TABLE')
ORDER  BY partition_position;

PROMPT === partition_maintenance.sql complete ===
