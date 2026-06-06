-- TIER: T1 | OBSERVE | read-only validation of a Data Pump DIRECTORY object
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db backup dp-export-precheck "@sql/datapump_validate_directory.sql"
--
-- Purpose: confirm the named DIRECTORY object exists and that the invoking
-- (wallet-resolved) schema has the privileges Data Pump needs. NO data is changed.
--
-- Bind variable DP_DIR is set by the caller before this script runs, e.g.:
--   DEFINE DP_DIR = DATA_PUMP_DIR
-- The export/import wrapper scripts DEFINE this from --directory.
--
-- Works on 19c and 23ai (DBA/ALL_DIRECTORIES and *_TAB_PRIVS are stable across both).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
WHENEVER SQLERROR EXIT 3

COLUMN directory_name FORMAT A30
COLUMN directory_path FORMAT A120
COLUMN privilege      FORMAT A12
COLUMN grantee        FORMAT A30

PROMPT === Data Pump DIRECTORY validation: &DP_DIR ===

-- 1. Existence + OS path. If the directory object does not exist this returns
--    zero rows; the wrapper treats a missing directory as a precheck failure.
SELECT directory_name, directory_path
FROM   all_directories
WHERE  directory_name = UPPER('&DP_DIR');

-- 2. Privileges available to the CURRENT (wallet) user on that directory.
--    Data Pump export needs READ+WRITE; import needs READ (and WRITE for logs).
SELECT p.privilege, p.grantee
FROM   all_tab_privs p
WHERE  p.table_name = UPPER('&DP_DIR')
AND    p.privilege IN ('READ', 'WRITE')
ORDER  BY p.privilege;

-- 3. Hard gate: raise a SQLcl error (exit 3 = ERR_PRECHECK) if the directory
--    object is absent, so the wrapper aborts BEFORE attempting expdp/impdp.
DECLARE
  v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   all_directories
  WHERE  directory_name = UPPER('&DP_DIR');
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20030,
      'DIRECTORY object '||UPPER('&DP_DIR')||' not found or not visible to this user.');
  END IF;
END;
/

PROMPT === directory validation complete ===
