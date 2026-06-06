-- dst_status.sql
-- TIER: T1 | OBSERVE | read-only Time Zone (DST) version + readiness report
-- Mechanism: sqlcl-mcp (run-sql via saved connection dba_ai_conn). No SYS/SYSTEM.
-- Reports the database's current DSTv version vs the timezone files available in
-- the Oracle Home, and any in-flight DBMS_DST upgrade state. This is the read-only
-- precheck for the DST patch flow (scripts/dst_prepare.sh/.ps1 + the T3 upgrade
-- window in references/runbooks.md#dst-apply).
-- Runs on Oracle 19c AND 23ai, EE (single_instance + Data Guard). No DML/DDL.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Current database DST (time zone) version ===
COLUMN property_name  FORMAT A28
COLUMN property_value FORMAT A20
SELECT property_name, property_value
FROM   database_properties
WHERE  property_name IN ('DST_PRIMARY_TT_VERSION',
                         'DST_SECONDARY_TT_VERSION',
                         'DST_UPGRADE_STATE');

PROMPT
PROMPT === DST version recorded in V$TIMEZONE_FILE ===
COLUMN filename FORMAT A24
SELECT filename, version, con_id
FROM   v$timezone_file
ORDER  BY con_id;

PROMPT
PROMPT === Highest DST version available in this ORACLE_HOME (DBMS_DST) ===
-- DBMS_DST.GET_LATEST_TIMEZONE_VERSION reflects the timezone files physically
-- present in the home (i.e. what an OS-side DST patch has staged). If this is
-- higher than DST_PRIMARY_TT_VERSION above, an in-DB DST upgrade is pending.
SET SERVEROUTPUT ON
DECLARE
  v_latest  PLS_INTEGER;
  v_current PLS_INTEGER;
BEGIN
  v_latest  := DBMS_DST.GET_LATEST_TIMEZONE_VERSION;
  SELECT TO_NUMBER(property_value) INTO v_current
  FROM   database_properties
  WHERE  property_name = 'DST_PRIMARY_TT_VERSION';
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_current_version=' || v_current);
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_latest_in_home='  || v_latest);
  DBMS_OUTPUT.PUT_LINE('KEYVAL dst_upgrade_pending=' ||
    CASE WHEN v_latest > v_current THEN 'YES' ELSE 'NO' END);
EXCEPTION
  WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL dst_probe_error=' || SQLCODE);
END;
/

PROMPT
PROMPT === Affected TSTZ data preview (per-table counts, if a prepare window ran) ===
-- DBMS_DST.BEGIN_PREPARE/FIND_AFFECTED_TABLES populates these tables. If empty,
-- no prepare window has been run yet (run scripts/dst_prepare.sh --execute first).
COLUMN table_owner FORMAT A24
COLUMN table_name  FORMAT A30
COLUMN rowcount    FORMAT 999999999
BEGIN
  NULL;
END;
/
SELECT table_owner, table_name, rowcount, error_count
FROM   sys.dst$affected_tables
ORDER  BY rowcount DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === DST error log (sys.dst$error_table) — must be EMPTY before applying ===
COLUMN table_owner FORMAT A24
COLUMN table_name  FORMAT A30
COLUMN error_number FORMAT 9999999
SELECT table_owner, table_name, error_number
FROM   sys.dst$error_table
FETCH FIRST 30 ROWS ONLY;

PROMPT === dst_status.sql complete ===
