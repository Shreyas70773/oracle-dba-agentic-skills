-- sequence_maintenance.sql
-- TIER: T2 | REVERSIBLE | ALTER SEQUENCE cache size (tune contention) — single named sequence
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE SEQ_OWNER=APP  DEFINE SEQ_NAME=ORDERS_SEQ  DEFINE SEQ_CACHE=1000  then @sequence_maintenance.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- Reversible/low-blast-radius: ALTER SEQUENCE ... CACHE only changes how many values
-- are pre-allocated per node; it does NOT reset NEXTVAL and does not lose data. To
-- reverse, ALTER back to the previous cache value. NOORDER + a large CACHE is the
-- standard RAC contention fix (row cache / SQ enqueue / 'sequence' waits).
--
-- Idempotent: if the sequence already has the requested CACHE/ORDER, this is a no-op
-- (the ALTER is skipped). We never CREATE or DROP a sequence here (DROP = T3 runbook).
--
-- DEFINE SEQ_OWNER  schema owning the sequence (required)
-- DEFINE SEQ_NAME   sequence name (required)
-- DEFINE SEQ_CACHE  desired cache size (required; >= 2, or 0 to request NOCACHE)
-- DEFINE SEQ_ORDER  ORDER | NOORDER (default NOORDER — best for RAC scalability)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE SEQ_ORDER = NOORDER

PROMPT === Current sequence definition BEFORE — DBA_SEQUENCES ===
COLUMN sequence_owner FORMAT A24
COLUMN sequence_name  FORMAT A30
COLUMN cache_size     FORMAT 99999990
COLUMN order_flag     FORMAT A6
SELECT sequence_owner, sequence_name, cache_size, order_flag, last_number
FROM   dba_sequences
WHERE  sequence_owner = UPPER('&&SEQ_OWNER')
  AND  sequence_name  = UPPER('&&SEQ_NAME');

DECLARE
  v_cur_cache  NUMBER;
  v_cur_order  VARCHAR2(1);
  v_owner      VARCHAR2(128) := UPPER('&&SEQ_OWNER');
  v_name       VARCHAR2(128) := UPPER('&&SEQ_NAME');
  v_want_cache NUMBER        := TO_NUMBER('&&SEQ_CACHE');
  v_want_order VARCHAR2(8)   := UPPER('&&SEQ_ORDER');
  v_cnt        PLS_INTEGER;
  v_cache_clause VARCHAR2(40);
  v_order_clause VARCHAR2(10);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_sequences
   WHERE sequence_owner = v_owner AND sequence_name = v_name;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20001, 'Sequence '||v_owner||'.'||v_name||' not found.');
  END IF;

  SELECT cache_size, order_flag INTO v_cur_cache, v_cur_order
    FROM dba_sequences WHERE sequence_owner = v_owner AND sequence_name = v_name;

  v_cache_clause := CASE WHEN v_want_cache <= 0 THEN 'NOCACHE'
                        ELSE 'CACHE ' || TO_CHAR(v_want_cache) END;
  v_order_clause := CASE WHEN v_want_order = 'ORDER' THEN 'ORDER' ELSE 'NOORDER' END;

  IF v_cur_cache = NVL(v_want_cache,0)
     AND v_cur_order = CASE WHEN v_want_order='ORDER' THEN 'Y' ELSE 'N' END THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL seq_altered=0');
    DBMS_OUTPUT.PUT_LINE('Sequence already at desired CACHE/'||v_order_clause||'; no-op.');
  ELSE
    EXECUTE IMMEDIATE 'ALTER SEQUENCE "'||v_owner||'"."'||v_name||'" '
                      || v_cache_clause || ' ' || v_order_clause;
    DBMS_OUTPUT.PUT_LINE('KEYVAL seq_altered=1');
    DBMS_OUTPUT.PUT_LINE('Altered '||v_owner||'.'||v_name||' -> '||v_cache_clause||' '||v_order_clause);
  END IF;
END;
/

PROMPT === Sequence definition AFTER (postcheck) — DBA_SEQUENCES ===
SELECT sequence_owner, sequence_name, cache_size, order_flag, last_number
FROM   dba_sequences
WHERE  sequence_owner = UPPER('&&SEQ_OWNER')
  AND  sequence_name  = UPPER('&&SEQ_NAME');

PROMPT === sequence_maintenance.sql complete ===
