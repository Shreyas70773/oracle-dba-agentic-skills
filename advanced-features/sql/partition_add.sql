-- partition_add.sql
-- TIER: T2 | REVERSIBLE | add ONE range/list partition to an ALREADY-partitioned table, idempotent
-- Run via SQLcl saved connection dba_ai_conn through the partition_maint wrapper (--dry-run default).
-- This is routine partition MAINTENANCE on an existing partitioned table (e.g. pre-create next
-- month's RANGE partition, or a new LIST value). It does NOT convert a heap table to partitioned
-- -- that whole-segment rewrite is structural/high-blast and lives in
-- references/runbooks.md#partition-convert (TIER 3).
-- Reversible: a freshly ADDED, empty partition can be DROPped (rollback companion below in wrapper).
-- Runs on Oracle 19c and 23ai, EE.
--
-- NOTE: if the table uses INTERVAL partitioning, Oracle creates new RANGE partitions
-- automatically on insert -- this script detects that and no-ops with a clear message.
--
-- Required DEFINEs (wrapper validates identifiers + high-value):
--   DEFINE TGT_OWNER = SALES
--   DEFINE TGT_TABLE = FACT_SALES
--   DEFINE PART_NAME = P_2026_07
--   DEFINE PART_TYPE = RANGE                 -- RANGE | LIST
--   DEFINE HIGH_VALUE = TO_DATE('2026-08-01','YYYY-MM-DD')  -- RANGE: VALUES LESS THAN (...)
--                                                            -- LIST : the value list, e.g. 'WEST','SW'

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 300
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table   VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_part    VARCHAR2(128) := UPPER('&PART_NAME');
  v_ptype   VARCHAR2(10)  := UPPER('&PART_TYPE');
  v_hv      VARCHAR2(4000):= '&HIGH_VALUE';
  v_is_part NUMBER;
  v_interval VARCHAR2(1000);
  v_exists  NUMBER;
BEGIN
  -- Must already be a partitioned table.
  SELECT COUNT(*) INTO v_is_part
  FROM   dba_part_tables WHERE owner=v_owner AND table_name=v_table;
  IF v_is_part = 0 THEN
    RAISE_APPLICATION_ERROR(-20007,
      'KEYVAL outcome=fail reason=not_partitioned owner='||v_owner||' table='||v_table
      ||' hint=use_runbook_partition-convert_to_partition_a_heap_table');
  END IF;

  -- Interval-partitioned RANGE tables auto-create partitions; manual ADD is unnecessary.
  BEGIN
    SELECT interval INTO v_interval
    FROM dba_part_tables WHERE owner=v_owner AND table_name=v_table;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_interval := NULL; END;

  IF v_interval IS NOT NULL AND v_ptype='RANGE' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=interval_partitioned_auto_creates owner='
      ||v_owner||' table='||v_table||' interval='||v_interval);
    RETURN;
  END IF;

  -- Idempotent: partition name already present -> no-op.
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tab_partitions
  WHERE  table_owner=v_owner AND table_name=v_table AND partition_name=v_part;
  IF v_exists > 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=partition_exists owner='
      ||v_owner||' table='||v_table||' partition='||v_part);
    RETURN;
  END IF;

  IF v_ptype = 'RANGE' THEN
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table
      ||'" ADD PARTITION "'||v_part||'" VALUES LESS THAN ('||v_hv||')';
  ELSIF v_ptype = 'LIST' THEN
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table
      ||'" ADD PARTITION "'||v_part||'" VALUES ('||v_hv||')';
  ELSE
    RAISE_APPLICATION_ERROR(-20008,'KEYVAL outcome=fail reason=bad_part_type value='||v_ptype);
  END IF;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=partition_added owner='||v_owner
    ||' table='||v_table||' partition='||v_part||' type='||v_ptype);
END;
/

PROMPT === partition_add.sql complete ===
