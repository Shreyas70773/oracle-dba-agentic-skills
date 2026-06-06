-- tablespace_defrag.sql
-- TIER: T2 | REVERSIBLE | tablespace defragmentation: coalesce free extents + rebuild UNUSABLE indexes
-- Run via: connect_db storage ts-defrag "@sql/tablespace_defrag.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE TS_NAME = <tablespace_name>
--   DEFINE DF_OP   = COALESCE | REBUILD_IDX | INFO   (default COALESCE)
--
-- WHAT THIS DOES (non-destructive defragmentation):
--   COALESCE      ALTER TABLESPACE <ts> COALESCE — merges *adjacent free* extents in a
--                 dictionary/segment free-extent sense. (Locally-managed tablespaces auto-coalesce,
--                 so on LMT this is effectively a harmless no-op; it is still safe + idempotent and
--                 we report that.) This addresses FREE-SPACE fragmentation, not in-segment bloat.
--   REBUILD_IDX   Rebuild ONLINE any indexes in the tablespace that are UNUSABLE (defragments index
--                 structures without dropping anything; fully reversible / re-runnable).
--   INFO          Read-only: report free-extent fragmentation (count + largest contiguous chunk).
--
-- NOTE: true *segment* defragmentation (reclaiming in-table dead space) is done by
-- segment_reorg.sql (online MOVE) for T2, or by segment SHRINK which is T3
-- (runbooks.md#datafile-segment-shrink). This script only does the safe, reversible
-- tablespace-level coalescing + online index rebuilds. Idempotent across re-runs. 19c & 23ai EE.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_name VARCHAR2(128) := UPPER('&TS_NAME');
  v_op   VARCHAR2(16)  := UPPER('&DF_OP');
  v_cnt  INTEGER;
  v_frag INTEGER;
  v_ddl  VARCHAR2(2000);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_tablespaces WHERE tablespace_name = v_name;
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: tablespace '||v_name||' not found.');
    RAISE_APPLICATION_ERROR(-20020,'tablespace not found');
  END IF;

  IF v_op = 'INFO' THEN
    SELECT COUNT(*) INTO v_frag FROM dba_free_space WHERE tablespace_name = v_name;
    DBMS_OUTPUT.PUT_LINE('INFO: '||v_name||' free_extents='||v_frag);
    RETURN;

  ELSIF v_op = 'COALESCE' THEN
    v_ddl := 'ALTER TABLESPACE "'||v_name||'" COALESCE';
    DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: coalesced free extents in '||v_name||
                         ' (LMT auto-coalesces; this is safe + idempotent).');

  ELSIF v_op = 'REBUILD_IDX' THEN
    v_cnt := 0;
    FOR r IN (SELECT owner, index_name FROM dba_indexes
               WHERE tablespace_name = v_name AND status = 'UNUSABLE') LOOP
      v_ddl := 'ALTER INDEX "'||r.owner||'"."'||r.index_name||'" REBUILD ONLINE';
      DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
      EXECUTE IMMEDIATE v_ddl;
      v_cnt := v_cnt + 1;
    END LOOP;
    IF v_cnt = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: no UNUSABLE indexes in '||v_name||'.');
    ELSE
      DBMS_OUTPUT.PUT_LINE('OK: rebuilt '||v_cnt||' index(es) online in '||v_name||'.');
    END IF;

  ELSE
    RAISE_APPLICATION_ERROR(-20021,'DF_OP must be COALESCE | REBUILD_IDX | INFO');
  END IF;
END;
/

-- Echo free-space fragmentation after the operation (postcheck input).
COLUMN tablespace_name FORMAT A30
COLUMN free_extents    FORMAT 99999990
COLUMN max_chunk_gb    FORMAT 999990.99
COLUMN total_free_gb   FORMAT 999990.99
SELECT tablespace_name,
       COUNT(*)                          AS free_extents,
       ROUND(MAX(bytes)/1073741824,2)    AS max_chunk_gb,
       ROUND(SUM(bytes)/1073741824,2)    AS total_free_gb
FROM   dba_free_space
WHERE  tablespace_name = UPPER('&TS_NAME')
GROUP  BY tablespace_name;
