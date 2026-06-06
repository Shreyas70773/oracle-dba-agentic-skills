-- final_backup_verify.sql
-- TIER: T1 | OBSERVE | postcheck: confirm a recent COMPLETED whole-DB RMAN backup
-- Run via SQLcl saved connection dba_ai_conn. The wrapper DEFINEs &MAX_AGE_HOURS:
--   @final_backup_verify.sql
-- Exits FAILURE (non-zero, exit 7 = ERR_POSTCHECK) when there is NO COMPLETED
-- DB FULL/INCR backup job within &MAX_AGE_HOURS, so the final-backup wrapper's
-- postcheck fails closed (you must NOT decommission without a verified final backup).
-- Runs on Oracle 19c and 23ai.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 7
WHENEVER OSERROR  EXIT 7

DECLARE
  v_max_age   NUMBER := TO_NUMBER('&MAX_AGE_HOURS');
  v_jobs      PLS_INTEGER;
  v_newest    DATE;
BEGIN
  SELECT COUNT(*), MAX(end_time)
    INTO v_jobs, v_newest
    FROM v$rman_backup_job_details
   WHERE input_type IN ('DB FULL','DB INCR')
     AND status = 'COMPLETED'
     AND end_time > SYSDATE - (v_max_age/24);

  DBMS_OUTPUT.PUT_LINE('KEYVAL completed_db_backups_in_window=' || v_jobs);
  DBMS_OUTPUT.PUT_LINE('KEYVAL newest_db_backup=' ||
                       NVL(TO_CHAR(v_newest,'YYYY-MM-DD HH24:MI'),'NONE'));

  IF v_jobs = 0 THEN
    RAISE_APPLICATION_ERROR(-20040,
      'Final-backup verify FAILED: no COMPLETED DB FULL/INCR backup within ' ||
      v_max_age || ' hours. Do NOT proceed with decommission.');
  END IF;

  DBMS_OUTPUT.PUT_LINE('VERIFY=OK newest=' || TO_CHAR(v_newest,'YYYY-MM-DD HH24:MI'));
END;
/

PROMPT === final_backup_verify.sql complete ===
