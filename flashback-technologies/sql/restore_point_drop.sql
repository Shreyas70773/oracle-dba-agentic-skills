-- restore_point_drop.sql
-- TIER: T2 | REVERSIBLE | drop a restore point — idempotent
-- Run via: connect_db flashback rp-drop "DEFINE RP_NAME=... @sql/restore_point_drop.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. On-prem.
--
-- Caller DEFINEs (wrapper validates RP_NAME upstream):
--   DEFINE RP_NAME = <restore_point_name>
--
-- Behaviour:
--   * If the restore point does NOT exist -> NOOP (prints NOOP, exit 0).
--   * Otherwise DROP RESTORE POINT <name>.
--
-- WARNING (handled loudly by the wrapper too): dropping a GUARANTEED restore point RELEASES
-- the flashback log space it pinned. After the drop you can NO LONGER flash the database
-- back to that point. The wrapper requires --execute AND --confirm-drop for this reason.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt  INTEGER;
  v_guar VARCHAR2(8);
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   v$restore_point
  WHERE  UPPER(name) = UPPER('&RP_NAME');

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: restore point '||UPPER('&RP_NAME')||' does not exist.');
    RETURN;
  END IF;

  SELECT MAX(guarantee_flashback_database) INTO v_guar
  FROM   v$restore_point WHERE UPPER(name) = UPPER('&RP_NAME');

  EXECUTE IMMEDIATE 'DROP RESTORE POINT "'||UPPER('&RP_NAME')||'"';
  IF v_guar = 'YES' THEN
    DBMS_OUTPUT.PUT_LINE('OK: dropped GUARANTEED restore point '||UPPER('&RP_NAME')||' (flashback space released).');
  ELSE
    DBMS_OUTPUT.PUT_LINE('OK: dropped restore point '||UPPER('&RP_NAME')||'.');
  END IF;
END;
/

-- Postcheck echo: should now be ABSENT.
SET HEADING OFF
SELECT 'KEYVAL restore_point_present=' ||
       TO_CHAR(COUNT(*)) AS info
FROM   v$restore_point
WHERE  UPPER(name) = UPPER('&RP_NAME');
SET HEADING ON
