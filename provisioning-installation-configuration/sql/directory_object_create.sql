-- TIER: T2 | REVERSIBLE | create/repoint an Oracle DIRECTORY object + grant (idempotent)
-- Run via: connect_db provisioning dir-object-create "@sql/directory_object_create.sql"
-- mechanism: sqlcl-mcp
--
-- Caller DEFINEs before running:
--   DEFINE DIR_NAME = <DIRECTORY_OBJECT_NAME>   (e.g. DATA_PUMP_BACKUP_DIR)
--   DEFINE DIR_PATH = <os_path>                 (e.g. /u01/dpdump  or  D:\oradata\dpdump)
--   DEFINE DIR_GRANTEE = <role_or_user>         (optional; grant READ,WRITE; empty = no grant)
--   DEFINE DIR_GRANT  = <READ|WRITE|READWRITE>  (default READWRITE; only used if grantee set)
--
-- Behaviour:
--   * CREATE OR REPLACE DIRECTORY is itself idempotent for the definition, but we
--     first compare the existing path: if the directory already points to DIR_PATH
--     (and any requested grant already exists) -> NOOP. Otherwise (re)create + grant.
--   * Reversible: DROP DIRECTORY <name>;  (the OS files are untouched by drop).
--
-- !! The OS path must already exist and be readable/writable by the Oracle software
--    owner. Creating the OS directory itself is a HOST action -> see the .sh/.ps1
--    wrapper / runbook; CREATE DIRECTORY only registers the path in the data dictionary.
--
-- SECURITY: a DIRECTORY object exposes an OS path to the database. Grant the minimum
--    (prefer a role, prefer READ-only when WRITE is not needed). Never point a
--    directory at $ORACLE_HOME, the audit dest, or other sensitive locations.
--
-- 19c vs 23ai: CREATE OR REPLACE DIRECTORY / GRANT READ,WRITE ON DIRECTORY identical.
--    all_directories / dba_directories present in both.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN directory_name FORMAT A30
COLUMN directory_path FORMAT A60
COLUMN grantee FORMAT A24
COLUMN privilege FORMAT A12

DECLARE
  v_name    VARCHAR2(128) := UPPER('&DIR_NAME');
  v_path    VARCHAR2(4000):= '&DIR_PATH';
  v_grantee VARCHAR2(128) := UPPER('&DIR_GRANTEE');
  v_grant   VARCHAR2(12)  := UPPER('&DIR_GRANT');
  v_cur     VARCHAR2(4000);
  v_cnt     INTEGER;
  v_made    BOOLEAN := FALSE;
  v_priv_list VARCHAR2(20);
BEGIN
  IF NOT REGEXP_LIKE(v_name, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20030, 'Invalid directory object name "'||v_name||'".');
  END IF;
  IF v_path IS NULL OR v_path = '' THEN
    RAISE_APPLICATION_ERROR(-20031, 'DIR_PATH is required.');
  END IF;
  -- Reject characters that could break out of the quoted DDL literal.
  IF INSTR(v_path, '''') > 0 THEN
    RAISE_APPLICATION_ERROR(-20032, 'DIR_PATH must not contain single quotes.');
  END IF;
  IF v_grant NOT IN ('READ','WRITE','READWRITE') THEN v_grant := 'READWRITE'; END IF;

  BEGIN
    SELECT directory_path INTO v_cur FROM dba_directories WHERE directory_name = v_name;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_cur := NULL; END;

  IF v_cur IS NULL OR v_cur <> v_path THEN
    EXECUTE IMMEDIATE 'CREATE OR REPLACE DIRECTORY '||v_name||' AS '''||v_path||'''';
    DBMS_OUTPUT.PUT_LINE('OK: directory '||v_name||' -> '''||v_path||'''.');
    v_made := TRUE;
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOOP: directory '||v_name||' already points to '''||v_path||'''.');
  END IF;

  -- Optional grant (idempotent: GRANT is harmless if already held).
  IF v_grantee IS NOT NULL AND v_grantee <> '' THEN
    IF NOT REGEXP_LIKE(v_grantee, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
      RAISE_APPLICATION_ERROR(-20033, 'Invalid grantee "'||v_grantee||'".');
    END IF;
    v_priv_list := CASE v_grant WHEN 'READWRITE' THEN 'READ,WRITE' ELSE v_grant END;

    SELECT COUNT(DISTINCT privilege) INTO v_cnt
    FROM   dba_tab_privs
    WHERE  table_name = v_name AND grantee = v_grantee
      AND  privilege IN ('READ','WRITE')
      AND  ( (v_grant = 'READWRITE') OR privilege = v_grant );

    IF (v_grant = 'READWRITE' AND v_cnt >= 2)
       OR (v_grant <> 'READWRITE' AND v_cnt >= 1) THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: grant '||v_priv_list||' ON '||v_name||' TO '||v_grantee||' already present.');
    ELSE
      EXECUTE IMMEDIATE 'GRANT '||v_priv_list||' ON DIRECTORY '||v_name||' TO '||v_grantee;
      DBMS_OUTPUT.PUT_LINE('OK: granted '||v_priv_list||' ON '||v_name||' TO '||v_grantee||'.');
    END IF;
  END IF;
END;
/

PROMPT === resulting directory + privileges ===
SELECT directory_name, directory_path FROM dba_directories WHERE directory_name = UPPER('&DIR_NAME');
SELECT grantee, privilege FROM dba_tab_privs
WHERE  table_name = UPPER('&DIR_NAME') AND privilege IN ('READ','WRITE')
ORDER  BY grantee, privilege;
