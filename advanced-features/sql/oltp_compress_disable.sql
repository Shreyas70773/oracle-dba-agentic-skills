-- oltp_compress_disable.sql
-- TIER: T2 | REVERSIBLE | turn OFF Advanced Row (OLTP) compression on ONE table, idempotent
-- This is the ROLLBACK companion to oltp_compress_enable.sql. Run via the wrapper script
-- with --execute. Sets NOCOMPRESS (future rows) and optionally MOVE ONLINE to re-expand
-- the existing rows. Reversible by re-running the enable script.
-- Runs on Oracle 19c and 23ai, EE.
--
-- Required DEFINEs:
--   DEFINE TGT_OWNER  = HR
--   DEFINE TGT_TABLE  = ORDERS
--   DEFINE ONLINE_MOVE = YES   -- YES => MOVE ONLINE to physically de-compress existing rows

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&TGT_OWNER');
  v_table   VARCHAR2(128) := UPPER('&TGT_TABLE');
  v_online  VARCHAR2(8)   := UPPER('&ONLINE_MOVE');
  v_comp    VARCHAR2(30);
  v_exists  NUMBER;
BEGIN
  SELECT COUNT(*) INTO v_exists
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;
  IF v_exists = 0 THEN
    RAISE_APPLICATION_ERROR(-20001,
      'KEYVAL outcome=fail reason=table_not_found owner='||v_owner||' table='||v_table);
  END IF;

  SELECT NVL(compression,'DISABLED') INTO v_comp
  FROM   dba_tables WHERE owner = v_owner AND table_name = v_table;

  -- Idempotent guard: already uncompressed -> no-op.
  IF v_comp = 'DISABLED' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=noop reason=already_nocompress owner='
      ||v_owner||' table='||v_table);
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" NOCOMPRESS';
  DBMS_OUTPUT.PUT_LINE('KEYVAL step=nocompress_set owner='||v_owner||' table='||v_table);

  IF v_online = 'YES' THEN
    EXECUTE IMMEDIATE 'ALTER TABLE "'||v_owner||'"."'||v_table||'" MOVE ONLINE';
    DBMS_OUTPUT.PUT_LINE('KEYVAL step=online_move_decompress_done owner='||v_owner||' table='||v_table);
  END IF;

  DBMS_OUTPUT.PUT_LINE('KEYVAL outcome=ok action=oltp_compress_disabled owner='
    ||v_owner||' table='||v_table);
END;
/

PROMPT === oltp_compress_disable.sql complete ===
