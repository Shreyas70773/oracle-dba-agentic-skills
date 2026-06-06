-- datapump_validate_directory.sql
-- TIER: T1 | OBSERVE | read-only validation of a Data Pump DIRECTORY object
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db decommission archive-precheck "@sql/datapump_validate_directory.sql"
--
-- Purpose: confirm the named DIRECTORY object exists and that the invoking
-- (wallet-resolved) schema has the privileges Data Pump needs. NO data is changed.
-- The caller DEFINEs DP_DIR before running (the archival/final-backup wrappers set
-- it from --directory). Raises exit 3 (ERR_PRECHECK) if the directory is missing.
-- Works on 19c and 23ai (ALL_DIRECTORIES / ALL_TAB_PRIVS are stable across both).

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

SELECT directory_name, directory_path
FROM   all_directories
WHERE  directory_name = UPPER('&DP_DIR');

SELECT p.privilege, p.grantee
FROM   all_tab_privs p
WHERE  p.table_name = UPPER('&DP_DIR')
AND    p.privilege IN ('READ', 'WRITE')
ORDER  BY p.privilege;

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
