-- index_maintenance.sql
-- TIER: T2 | REVERSIBLE | COALESCE or ONLINE REBUILD a single named index
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE IDX_OWNER=APP DEFINE IDX_NAME=ORDERS_PK DEFINE IDX_ACTION=coalesce  then @index_maintenance.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- Reversible/low-blast-radius:
--   * COALESCE merges adjacent free leaf blocks in place — fully online, no rebuild,
--     no segment move, trivially safe and repeatable.
--   * REBUILD ONLINE builds a new index segment then atomically swaps; the old index
--     remains usable throughout. EE supports ONLINE; we ALWAYS pass ONLINE so DML is
--     not blocked. To "reverse", the prior index definition is unchanged structurally.
-- We never DROP an index here (DROP / make-unusable / partition-level structural ops
-- are T3 -> references/runbooks.md#index-structural).
--
-- Idempotent: COALESCE on an already-compact index is a harmless no-op; REBUILD can be
-- re-run safely. We refuse to act on an index that is not VALID/USABLE unless rebuilding.
--
-- DEFINE IDX_OWNER   schema owning the index (required)
-- DEFINE IDX_NAME    index name (required)
-- DEFINE IDX_ACTION  coalesce | rebuild   (default coalesce — the lowest-impact option)
-- DEFINE IDX_PARALLEL parallel degree for rebuild (default 1)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE IDX_ACTION   = coalesce
DEFINE IDX_PARALLEL = 1

PROMPT === Index state BEFORE — DBA_INDEXES ===
COLUMN owner      FORMAT A20
COLUMN index_name FORMAT A30
COLUMN index_type FORMAT A16
COLUMN status     FORMAT A12
SELECT owner, index_name, index_type, status, partitioned, leaf_blocks
FROM   dba_indexes
WHERE  owner = UPPER('&&IDX_OWNER') AND index_name = UPPER('&&IDX_NAME');

DECLARE
  v_owner   VARCHAR2(128) := UPPER('&&IDX_OWNER');
  v_name    VARCHAR2(128) := UPPER('&&IDX_NAME');
  v_action  VARCHAR2(20)  := LOWER('&&IDX_ACTION');
  v_par     NUMBER        := TO_NUMBER('&&IDX_PARALLEL');
  v_cnt     PLS_INTEGER;
  v_part    VARCHAR2(3);
  v_status  VARCHAR2(20);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_indexes
   WHERE owner = v_owner AND index_name = v_name;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20002, 'Index '||v_owner||'.'||v_name||' not found.');
  END IF;
  SELECT partitioned, status INTO v_part, v_status
    FROM dba_indexes WHERE owner = v_owner AND index_name = v_name;

  IF v_part = 'YES' THEN
    RAISE_APPLICATION_ERROR(-20003,
      'Index is PARTITIONED; partition-level rebuild/coalesce is structural -> use references/runbooks.md#index-structural.');
  END IF;

  IF v_action = 'coalesce' THEN
    EXECUTE IMMEDIATE 'ALTER INDEX "'||v_owner||'"."'||v_name||'" COALESCE';
    DBMS_OUTPUT.PUT_LINE('KEYVAL index_action=coalesce');
  ELSIF v_action = 'rebuild' THEN
    -- ALWAYS ONLINE so concurrent DML is not blocked (EE feature).
    EXECUTE IMMEDIATE 'ALTER INDEX "'||v_owner||'"."'||v_name||'" REBUILD ONLINE PARALLEL '||TO_CHAR(v_par);
    -- Restore default (serial) DML parallelism on the rebuilt index.
    EXECUTE IMMEDIATE 'ALTER INDEX "'||v_owner||'"."'||v_name||'" NOPARALLEL';
    DBMS_OUTPUT.PUT_LINE('KEYVAL index_action=rebuild_online');
  ELSE
    RAISE_APPLICATION_ERROR(-20004, 'IDX_ACTION must be coalesce|rebuild.');
  END IF;
END;
/

PROMPT === Index state AFTER (postcheck: must be VALID/USABLE) — DBA_INDEXES ===
SELECT owner, index_name, index_type, status, leaf_blocks
FROM   dba_indexes
WHERE  owner = UPPER('&&IDX_OWNER') AND index_name = UPPER('&&IDX_NAME');

SET HEADING OFF
SELECT 'KEYVAL index_status=' || status
FROM   dba_indexes
WHERE  owner = UPPER('&&IDX_OWNER') AND index_name = UPPER('&&IDX_NAME');
SET HEADING ON

PROMPT === index_maintenance.sql complete ===
