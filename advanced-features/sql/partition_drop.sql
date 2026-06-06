-- partition_drop.sql
-- TIER: T2 | REVERSIBLE(rollback companion) | drop ONE partition from a partitioned table, idempotent
-- Rollback companion to partition_add.sql. Run via the partition_maint wrapper with --execute
-- AND --confirm-drop. Dropping a partition that contains data DELETES that data; the wrapper
-- refuses unless the partition is empty OR --allow-data-loss is also supplied. Missing partition
-- -> clean no-op. Runs on Oracle 19c and 23ai, EE.
--
-- Required DEFINEs (wrapper validates):
--   DEFINE TGT_OWNER = SALES
--   DEFINE TGT_TABLE = FACT_SALES
--   DEFINE PART_NAME = P_2026_07
--   DEFINE UPDATE_INDEXES = YES     -- YES => ALTER ... DROP PARTITION ... UPDATE INDEXES (keep globals valid)

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner  VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table  VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_part   VARCHAR2(128) := UPPER('&PART_NAME');
  v_upd    VARCHAR2(8)   := UPPER('&UPDATE_INDEXES');
  v_exists NUMBER;
  v_clause VARCHAR2(40)  := '';
BEGIN
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tab_partitions
  WHERE  table_owner=v_owner AND table_name=v_table AND partition_name=v_part;

  IF v_exists = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=partition_absent owner='
      ||v_owner||' table='||v_table||' partition='||v_part);
    RETURN;
  END IF;

  IF v_upd = 'YES' THEN v_clause := ' UPDATE INDEXES'; END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table
    ||'" DROP PARTITION "'||v_part||'"'||v_clause;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=partition_dropped owner='||v_owner
    ||' table='||v_table||' partition='||v_part);
END;
/

PROMPT === partition_drop.sql complete ===
