-- TIER: T1 | OBSERVE | read-only pre-flight for a schema-level Data Pump refresh
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning schema-refresh-precheck \
--     "DEFINE DP_DIR=DATA_PUMP_DIR DEFINE TGT_SCHEMAS=HR,SALES @sql/schema_refresh_precheck.sql"
--
-- Purpose: confirm the Data Pump DIRECTORY object exists and is usable, and report
-- the current footprint (object counts, segment size) of each TARGET schema that is
-- about to be refreshed (overwritten). NO data is changed. The destructive impdp
-- itself is run by scripts/schema_refresh.{sh,ps1} (T2, --execute, dry-run default).
--
-- Caller DEFINEs:
--   DEFINE DP_DIR       = DATA_PUMP_DIR     -- DIRECTORY object holding the dump
--   DEFINE TGT_SCHEMAS  = HR,SALES          -- comma-separated schemas to be refreshed
--
-- Exit 3 (ERR_PRECHECK) if the directory is absent so the wrapper aborts pre-impdp.
-- 19c & 23ai: stable (ALL_DIRECTORIES, DBA_SEGMENTS, DBA_USERS).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
WHENEVER SQLERROR EXIT 3

COLUMN directory_name FORMAT A30
COLUMN directory_path FORMAT A100
COLUMN username       FORMAT A30
COLUMN account_status FORMAT A20
COLUMN gb             FORMAT 999999.99
COLUMN objects        FORMAT 9999999

PROMPT === Data Pump DIRECTORY: &DP_DIR ===
SELECT directory_name, directory_path
FROM   all_directories
WHERE  directory_name = UPPER('&DP_DIR');

PROMPT === Target schema footprint (what will be replaced) ===
-- Note: TGT_SCHEMAS arrives as a CSV; we expand it inline for the report. The
-- wrapper passes the same list to impdp REMAP/SCHEMAS. Empty/absent schemas simply
-- return no rows (a fresh refresh into a new schema is legitimate).
WITH tgt AS (
  SELECT UPPER(TRIM(REGEXP_SUBSTR('&TGT_SCHEMAS','[^,]+',1,LEVEL))) AS schema_name
  FROM dual
  CONNECT BY REGEXP_SUBSTR('&TGT_SCHEMAS','[^,]+',1,LEVEL) IS NOT NULL
)
SELECT u.username, u.account_status,
       (SELECT COUNT(*) FROM dba_objects o WHERE o.owner = u.username) AS objects,
       NVL((SELECT SUM(bytes)/1024/1024/1024 FROM dba_segments s WHERE s.owner = u.username),0) AS gb
FROM   dba_users u
WHERE  u.username IN (SELECT schema_name FROM tgt)
ORDER  BY u.username;

-- Hard gate: the DIRECTORY object must exist (exit 3 otherwise).
DECLARE
  v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   all_directories
  WHERE  directory_name = UPPER('&DP_DIR');
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20120,
      'DIRECTORY object '||UPPER('&DP_DIR')||' not found or not visible; cannot refresh.');
  END IF;
END;
/

PROMPT === schema refresh precheck complete ===
