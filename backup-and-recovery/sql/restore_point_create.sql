-- TIER: T2 | REVERSIBLE | create a GUARANTEED restore point (idempotent)
-- Run via: connect_db backup rp-create "@sql/restore_point_create.sql"
--
-- Caller DEFINEs before running:
--   DEFINE RP_NAME = <restore_point_name>
--
-- Behaviour:
--   * If a restore point with this name already EXISTS -> no-op (prints NOOP, exit 0).
--   * Otherwise CREATE RESTORE POINT <name> GUARANTEE FLASHBACK DATABASE.
--
-- A GUARANTEED restore point reserves flashback log space until dropped, so this
-- is a reversible-but-space-consuming T2 action. The wrapper enforces --execute.
--
-- Preconditions (verified by the wrapper precheck, not here): DB in ARCHIVELOG,
-- db_recovery_file_dest / FRA configured, FLASHBACK-capable. Guaranteed restore
-- points do NOT require FLASHBACK DATABASE to be ON, but DO require ARCHIVELOG + FRA.
-- Stable across 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt
  FROM   v$restore_point
  WHERE  UPPER(name) = UPPER('&RP_NAME');

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: guaranteed restore point '||UPPER('&RP_NAME')||' already exists.');
  ELSE
    EXECUTE IMMEDIATE
      'CREATE RESTORE POINT "'||UPPER('&RP_NAME')||'" GUARANTEE FLASHBACK DATABASE';
    DBMS_OUTPUT.PUT_LINE('OK: created guaranteed restore point '||UPPER('&RP_NAME')||'.');
  END IF;
END;
/

-- Echo current state of the named restore point for the operator / postcheck.
COLUMN name              FORMAT A30
COLUMN guarantee_flashback_database FORMAT A6 HEADING 'GUAR'
COLUMN storage_size      FORMAT 999,999,999,999 HEADING 'STORAGE_BYTES'
SELECT name, guarantee_flashback_database, storage_size, time
FROM   v$restore_point
WHERE  UPPER(name) = UPPER('&RP_NAME');
