-- oltp_compress_enable.sql
-- TIER: T2 | REVERSIBLE | enable Advanced Row (OLTP) compression on ONE table, idempotent
-- Run via SQLcl saved connection dba_ai_conn through the oltp_compression wrapper script
-- (which enforces the --dry-run default). This file performs the actual DDL and is only
-- reached on --execute. Reversible: ALTER TABLE ... NOCOMPRESS + MOVE re-expands data.
-- Runs on Oracle 19c and 23ai, Enterprise Edition. Requires Advanced Compression Option.
--
-- Required DEFINEs (the wrapper validates and passes these):
--   DEFINE TGT_OWNER  = HR
--   DEFINE TGT_TABLE  = ORDERS
--   DEFINE ONLINE_MOVE = YES        -- YES => online MOVE rebuild to compress existing rows;
--                                   --        NO  => set attribute only (new/updated rows only)
--
-- IDEMPOTENCY: if the table already advertises COMPRESS_FOR like 'ADVANCED'/'OLTP'
-- (Advanced Row), this script DOES NOT re-move the segment; it is a clean no-op.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner    VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table    VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_online   VARCHAR2(8)   := UPPER('&ONLINE_MOVE');
  v_compfor  VARCHAR2(30);
  v_exists   NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_table;

  IF v_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20001,
      'KEYVAL outcome=fail reason=table_not_found owner='||v_owner||' table='||v_table);
  END IF;

  SELECT NVL(compress_for,'NONE') INTO v_compfor
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_table;

  -- Idempotent guard: Advanced Row (a.k.a. OLTP) already in effect -> no-op.
  IF v_compfor IN ('ADVANCED','OLTP') THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_oltp_compressed owner='
      ||v_owner||' table='||v_table||' compress_for='||v_compfor);
    RETURN;
  END IF;

  -- Step 1: set the attribute so all FUTURE conventional + direct-path inserts compress.
  -- 19c syntax "ROW STORE COMPRESS ADVANCED" == 23ai; both accept it.
  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" ROW STORE COMPRESS ADVANCED';
  DBMS_OUTPUT.PUT_LINE('KEYVAL step=attribute_set owner='||v_owner||' table='||v_table);

  -- Step 2 (optional): rebuild existing rows compressed via an ONLINE MOVE (no DML blocking).
  -- ALTER TABLE ... MOVE ONLINE keeps indexes valid and is restartable. Skip when ONLINE_MOVE=NO.
  IF v_online = 'YES' THEN
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" MOVE ONLINE';
    DBMS_OUTPUT.PUT_LINE('KEYVAL step=online_move_done owner='||v_owner||' table='||v_table);
  ELSE
    DBMS_OUTPUT.PUT_LINE('KEYVAL step=attribute_only owner='||v_owner||' table='||v_table
      ||' note=existing_rows_uncompressed_until_next_move');
  END IF;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=oltp_compress_enabled owner='
    ||v_owner||' table='||v_table);
END;
/

PROMPT === oltp_compress_enable.sql complete ===
