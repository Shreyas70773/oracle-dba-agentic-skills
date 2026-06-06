-- TIER: T2 | REVERSIBLE | put a TTS tablespace set into READ ONLY (and back) for export
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning tts-readonly \
--     "DEFINE TS_LIST=USERS,SALES_DATA DEFINE MODE=READONLY @sql/tts_set_readonly.sql"
--
-- Purpose: classic (non-FTEX) transportable tablespaces require the source
-- tablespaces to be READ ONLY while the metadata is exported and the datafiles are
-- copied. This script flips the listed tablespaces to READ ONLY, and can flip them
-- back to READ WRITE afterwards. FULLY REVERSIBLE: MODE=READWRITE restores the
-- original access mode. Run it via dba_ai_conn (sqlcl-mcp) around the T3 transport
-- runbook (references/runbooks.md#tts), which always restores READ WRITE in its
-- cleanup step.
--
-- Caller DEFINEs:
--   DEFINE TS_LIST = USERS,SALES_DATA      -- comma-separated tablespaces
--   DEFINE MODE    = READONLY | READWRITE  -- target access mode
--
-- Idempotency: a tablespace already in the requested mode is skipped (no error).
-- 19c & 23ai: identical. WHENEVER SQLERROR exits 1 so the wrapper detects failures.

SET FEEDBACK ON
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

DECLARE
  v_mode   VARCHAR2(20) := UPPER('&MODE');
  v_target VARCHAR2(20);
  v_now    VARCHAR2(20);
BEGIN
  IF v_mode = 'READONLY' THEN
    v_target := 'READ ONLY';
  ELSIF v_mode = 'READWRITE' THEN
    v_target := 'READ WRITE';
  ELSE
    RAISE_APPLICATION_ERROR(-20150, 'MODE must be READONLY or READWRITE; got '||v_mode);
  END IF;

  FOR r IN (
    SELECT UPPER(TRIM(REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL))) AS ts
    FROM dual
    CONNECT BY REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL) IS NOT NULL
  ) LOOP
    SELECT MAX(status) INTO v_now FROM dba_tablespaces WHERE tablespace_name = r.ts;
    IF v_now IS NULL THEN
      RAISE_APPLICATION_ERROR(-20151, 'Tablespace '||r.ts||' does not exist.');
    END IF;
    IF v_now = v_target THEN
      DBMS_OUTPUT.PUT_LINE('SKIP: '||r.ts||' already '||v_target);
    ELSE
      EXECUTE IMMEDIATE 'ALTER TABLESPACE "'||r.ts||'" '||v_target;
      DBMS_OUTPUT.PUT_LINE('SET '||v_target||': '||r.ts);
    END IF;
  END LOOP;
END;
/

PROMPT === resulting tablespace modes ===
COLUMN tablespace_name FORMAT A30
COLUMN status          FORMAT A12
SELECT tablespace_name, status
FROM   dba_tablespaces
WHERE  tablespace_name IN (
         SELECT UPPER(TRIM(REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL)))
         FROM dual CONNECT BY REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL) IS NOT NULL)
ORDER  BY tablespace_name;

PROMPT === tts set-mode complete ===
