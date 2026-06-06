-- segment_reorg.sql
-- TIER: T2 | REVERSIBLE | online segment/table reorganization via ALTER ... MOVE ONLINE (idempotent-aware)
-- Run via: connect_db storage seg-reorg "@sql/segment_reorg.sql"  (SQLcl MCP run-sql, dba_ai_conn)
--
-- Caller DEFINEs (the wrapper builds these from validated args):
--   DEFINE SEG_OWNER  = <schema>
--   DEFINE SEG_NAME   = <table_name>
--   DEFINE TGT_TS     = <destination tablespace, or same as current to defrag-in-place>
--   DEFINE DO_INDEXES = YES | NO   (YES => also REBUILD ONLINE all indexes on the table; default YES)
--
-- WHY ONLINE MOVE (not classic ALTER TABLE MOVE):
--   ALTER TABLE ... MOVE ONLINE (12c+) reorganizes the table while DML continues and
--   keeps indexes USABLE (no manual rebuild needed for the move itself). It rewrites the
--   segment compactly into TGT_TS, reclaiming row-level fragmentation / chained-row bloat
--   and resetting the segment's storage. This is the supported, low-risk reorg for EE.
--
-- REVERSIBILITY: an online move is itself reversible by moving back to the original
-- tablespace; it does not drop data. It does, however, consume space for the new copy
-- during the move and briefly doubles segment footprint. The wrapper enforces --dry-run
-- default + --execute, and a precheck confirms free space in TGT_TS.
--
-- SCOPE NOTE: this is for TABLE segments. For LOB/partition-level moves or DBMS_REDEFINITION
-- (online redefinition with structural change), see runbooks.md (reorg variants). Moving a
-- table that has BITMAP join indexes / domain indexes may need extra steps — see version-notes.
-- Stable across 19c & 23ai EE (MOVE ONLINE + index UPDATE INDEXES is identical).

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&SEG_OWNER');
  v_name    VARCHAR2(128) := UPPER('&SEG_NAME');
  v_tgt     VARCHAR2(128) := UPPER('&TGT_TS');
  v_doidx   VARCHAR2(8)   := UPPER('&DO_INDEXES');
  v_cur_ts  VARCHAR2(128);
  v_ddl     VARCHAR2(2000);
  v_cnt     INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_tables
   WHERE owner = v_owner AND table_name = v_name;
  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('ERROR: table '||v_owner||'.'||v_name||' not found.');
    RAISE_APPLICATION_ERROR(-20010,'table not found');
  END IF;

  SELECT tablespace_name INTO v_cur_ts FROM dba_tables
   WHERE owner = v_owner AND table_name = v_name;

  -- MOVE ONLINE rewrites the segment compactly. UPDATE INDEXES keeps indexes valid.
  v_ddl := 'ALTER TABLE "'||v_owner||'"."'||v_name||'" MOVE ONLINE TABLESPACE "'||v_tgt||'" UPDATE INDEXES';
  DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
  EXECUTE IMMEDIATE v_ddl;
  DBMS_OUTPUT.PUT_LINE('OK: moved/reorganized '||v_owner||'.'||v_name||
                       ' from '||v_cur_ts||' to '||v_tgt||' (online).');

  -- Optional: explicitly rebuild any UNUSABLE indexes online (MOVE ONLINE + UPDATE INDEXES
  -- normally leaves them USABLE, but rebuild any that are not, defensively).
  IF v_doidx = 'YES' THEN
    FOR r IN (SELECT index_name, owner FROM dba_indexes
               WHERE table_owner = v_owner AND table_name = v_name
                 AND status = 'UNUSABLE') LOOP
      v_ddl := 'ALTER INDEX "'||r.owner||'"."'||r.index_name||'" REBUILD ONLINE';
      DBMS_OUTPUT.PUT_LINE('DDL: '||v_ddl);
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: rebuilt index '||r.owner||'.'||r.index_name||' online.');
    END LOOP;
  END IF;
END;
/

-- Echo final state for operator / postcheck: new tablespace + any unusable indexes (should be 0).
COLUMN owner FORMAT A22
COLUMN table_name FORMAT A30
COLUMN tablespace_name FORMAT A26
SELECT owner, table_name, tablespace_name
FROM   dba_tables
WHERE  owner = UPPER('&SEG_OWNER') AND table_name = UPPER('&SEG_NAME');

PROMPT --- indexes still UNUSABLE (expect none) ---
SELECT owner, index_name, status
FROM   dba_indexes
WHERE  table_owner = UPPER('&SEG_OWNER') AND table_name = UPPER('&SEG_NAME')
  AND  status = 'UNUSABLE';
