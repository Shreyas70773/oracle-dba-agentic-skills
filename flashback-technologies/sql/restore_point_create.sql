-- restore_point_create.sql
-- TIER: T2 | REVERSIBLE | create a restore point (normal OR guaranteed) — idempotent
-- Run via: connect_db flashback rp-create "DEFINE RP_NAME=... RP_GUARANTEE=... @sql/restore_point_create.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem.
--
-- Caller DEFINEs (wrapper validates RP_NAME as an Oracle identifier upstream):
--   DEFINE RP_NAME      = <restore_point_name>
--   DEFINE RP_GUARANTEE = yes | no    -- yes => GUARANTEE FLASHBACK DATABASE (pins flashback logs)
--
-- Behaviour:
--   * If a restore point with this name already EXISTS -> NOOP (prints NOOP, exit 0).
--   * RP_GUARANTEE=no  -> CREATE RESTORE POINT <name>                        (lightweight bookmark)
--   * RP_GUARANTEE=yes -> CREATE RESTORE POINT <name> GUARANTEE FLASHBACK DATABASE
--
-- Preconditions (verified by the wrapper precheck, not here):
--   * A NORMAL restore point only needs the DB open.
--   * A GUARANTEED restore point requires ARCHIVELOG + configured FRA (db_recovery_file_dest).
--     It does NOT require FLASHBACK DATABASE to be ON. Stable across 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt   INTEGER;
  v_guar  VARCHAR2(8) := LOWER('&RP_GUARANTEE');
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   v$restore_point
  WHERE  UPPER(name) = UPPER('&RP_NAME');

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: restore point '||UPPER('&RP_NAME')||' already exists.');
  ELSIF v_guar = 'yes' THEN
    EXECUTE IMMEDIATE
      'CREATE RESTORE POINT "'||UPPER('&RP_NAME')||'" GUARANTEE FLASHBACK DATABASE';
    DBMS_OUTPUT.PUT_LINE('OK: created GUARANTEED restore point '||UPPER('&RP_NAME')||'.');
  ELSE
    EXECUTE IMMEDIATE
      'CREATE RESTORE POINT "'||UPPER('&RP_NAME')||'"';
    DBMS_OUTPUT.PUT_LINE('OK: created normal restore point '||UPPER('&RP_NAME')||'.');
  END IF;
END;
/

-- Echo current state for the operator / postcheck.
COLUMN name                          FORMAT A35
COLUMN guarantee_flashback_database  FORMAT A6 HEADING 'GUAR'
COLUMN storage_size                  FORMAT 999,999,999,999 HEADING 'STORAGE_BYTES'
SELECT name, guarantee_flashback_database, storage_size, time
FROM   v$restore_point
WHERE  UPPER(name) = UPPER('&RP_NAME');
