-- TIER: T1 | OBSERVE | read-only TTS self-containment check (TRANSPORTABLE SET violations)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning tts-check \
--     "DEFINE TS_LIST=USERS,SALES_DATA @sql/tts_check_transport_set.sql"
--
-- Purpose: verify a candidate tablespace set is self-contained and report what would
-- block a transportable-tablespace (TTS) export. Run this read-only check directly via
-- dba_ai_conn (sqlcl-mcp); the actual TTS transport is a T3 runbook
-- (references/runbooks.md#tts). It runs DBMS_TTS.TRANSPORT_SET_CHECK and reads
-- TRANSPORT_SET_VIOLATIONS. NO data is changed (DBMS_TTS check is read-only; it
-- populates a session/transient violations view).
--
-- Caller DEFINEs:
--   DEFINE TS_LIST   = USERS,SALES_DATA    -- comma-separated tablespace names
--   DEFINE FULL_CHK  = TRUE                -- TRUE checks referential integrity too
--
-- Exit 3 (ERR_PRECHECK) if the set is NOT self-contained (violations exist), so the
-- wrapper aborts before attempting the read-only/export step.
-- 19c & 23ai: DBMS_TTS and TRANSPORT_SET_VIOLATIONS are stable across both EE.

SET FEEDBACK OFF
SET HEADING ON
SET SERVEROUTPUT ON
SET LINESIZE 220
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 3

COLUMN tablespace_name FORMAT A30
COLUMN status          FORMAT A12
COLUMN contents        FORMAT A12
COLUMN violations      FORMAT A180

PROMPT === Candidate tablespaces: &TS_LIST ===
WITH ts AS (
  SELECT UPPER(TRIM(REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL))) AS tablespace_name
  FROM dual
  CONNECT BY REGEXP_SUBSTR('&TS_LIST','[^,]+',1,LEVEL) IS NOT NULL
)
SELECT d.tablespace_name, d.status, d.contents
FROM   dba_tablespaces d
WHERE  d.tablespace_name IN (SELECT tablespace_name FROM ts)
ORDER  BY d.tablespace_name;

PROMPT === Running DBMS_TTS.TRANSPORT_SET_CHECK ===
DECLARE
  v_full BOOLEAN := UPPER('&FULL_CHK') = 'TRUE';
BEGIN
  DBMS_TTS.TRANSPORT_SET_CHECK(ts_list => '&TS_LIST', incl_constraints => v_full,
                               full_check => v_full);
END;
/

PROMPT === Transport set violations (empty = self-contained, good) ===
SELECT violations FROM transport_set_violations;

-- Hard gate: any row in TRANSPORT_SET_VIOLATIONS means the set is not transportable
-- as-is. Fail the precheck (exit 3) and list the violations above for the operator.
DECLARE
  v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM transport_set_violations;
  IF v_cnt > 0 THEN
    RAISE_APPLICATION_ERROR(-20140,
      'Transport set is NOT self-contained: '||v_cnt||' violation(s). '||
      'Add the missing tablespaces or resolve dependencies before TTS.');
  END IF;
END;
/

PROMPT === tts self-containment check complete (self-contained) ===
