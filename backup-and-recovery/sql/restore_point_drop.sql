-- TIER: T2 | REVERSIBLE | drop a GUARANTEED restore point (idempotent)
-- Run via: connect_db backup rp-drop "@sql/restore_point_drop.sql"
--
-- Caller DEFINEs before running:
--   DEFINE RP_NAME = <restore_point_name>
--
-- WARNING: dropping a GUARANTEED restore point RELEASES the flashback log space
-- it was pinning. After this you can NO LONGER flash the database back to that
-- point. This is reversible only in the sense that you can re-create a NEW
-- restore point going forward; you cannot recover the discarded flashback window.
-- The wrapper enforces --execute and prints a loud warning.
--
-- Behaviour:
--   * If no restore point of this name exists -> no-op (prints NOOP, exit 0).
--   * Otherwise DROP RESTORE POINT <name>.
-- Stable across 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt   INTEGER;
  v_guar  VARCHAR2(3);
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   v$restore_point
  WHERE  UPPER(name) = UPPER('&RP_NAME');

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: restore point '||UPPER('&RP_NAME')||' does not exist.');
  ELSE
    SELECT MAX(guarantee_flashback_database) INTO v_guar
    FROM   v$restore_point
    WHERE  UPPER(name) = UPPER('&RP_NAME');
    EXECUTE IMMEDIATE 'DROP RESTORE POINT "'||UPPER('&RP_NAME')||'"';
    DBMS_OUTPUT.PUT_LINE('OK: dropped restore point '||UPPER('&RP_NAME')||
                         ' (guaranteed='||NVL(v_guar,'NO')||'); flashback space released.');
  END IF;
END;
/

-- Confirm it is gone (postcheck reads this: zero rows = success).
COLUMN name FORMAT A35
SELECT name FROM v$restore_point WHERE UPPER(name) = UPPER('&RP_NAME');
