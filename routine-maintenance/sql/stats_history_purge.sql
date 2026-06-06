-- stats_history_purge.sql
-- TIER: T2 | REVERSIBLE-BY-POLICY | purge optimizer stats history older than retention
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE STATS_ACTION=purge DEFINE STATS_RETENTION_DAYS=31  then @stats_history_purge.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- WHY T2 (reversible / low-blast-radius): the optimizer stats HISTORY (WRI$_OPTSTAT_*)
-- is the rollback buffer behind DBMS_STATS.RESTORE_TABLE_STATS. Purging it only removes
-- the ability to restore stats older than the retention window; it does NOT touch the
-- CURRENT statistics the optimizer uses. SMON purges this automatically; this script
-- only manages the policy and reclaims SYSAUX when automatic purge falls behind.
-- We NEVER purge inside the retention window (we refuse a smaller-than-retention age),
-- so a recently-gathered "good" stats snapshot you might want to RESTORE stays safe.
--
-- Idempotent: if nothing predates the (oldest available, retention) boundary the PURGE
-- is a no-op. Setting retention to the value it already has is also a no-op.
--
-- DEFINE STATS_ACTION          purge | set-retention   (default purge)
-- DEFINE STATS_RETENTION_DAYS  retention in DAYS; purge uses it as the floor, never
--                              purging anything newer than this (default 31)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE STATS_ACTION         = purge
DEFINE STATS_RETENTION_DAYS = 31

PROMPT === Stats history retention/oldest BEFORE — DBMS_STATS ===
SET HEADING OFF
SELECT 'KEYVAL stats_retention_days=' || TO_CHAR(DBMS_STATS.GET_STATS_HISTORY_RETENTION) FROM dual;
SELECT 'KEYVAL stats_oldest_available=' ||
       NVL(TO_CHAR(CAST(DBMS_STATS.GET_STATS_HISTORY_AVAILABILITY AS DATE),'YYYY-MM-DD'),'NONE') FROM dual;
SET HEADING ON

DECLARE
  v_action  VARCHAR2(20) := LOWER('&&STATS_ACTION');
  v_ret     NUMBER       := TO_NUMBER('&&STATS_RETENTION_DAYS');
  v_cur_ret NUMBER;
  v_oldest  TIMESTAMP WITH TIME ZONE;
  v_before  TIMESTAMP WITH TIME ZONE;
BEGIN
  v_cur_ret := DBMS_STATS.GET_STATS_HISTORY_RETENTION;

  IF v_action = 'set-retention' THEN
    IF v_cur_ret = v_ret THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL stats_retention_changed=0');
    ELSE
      DBMS_STATS.ALTER_STATS_HISTORY_RETENTION(retention => v_ret);
      DBMS_OUTPUT.PUT_LINE('KEYVAL stats_retention_changed=1');
      DBMS_OUTPUT.PUT_LINE('Stats history retention set to '||v_ret||' days.');
    END IF;
    RETURN;
  END IF;

  -- purge action: never purge anything newer than the retention window.
  v_oldest := DBMS_STATS.GET_STATS_HISTORY_AVAILABILITY;
  v_before := SYSTIMESTAMP - NUMTODSINTERVAL(v_ret, 'DAY');

  IF v_oldest IS NULL OR v_oldest >= v_before THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL stats_history_purged=0');
    DBMS_OUTPUT.PUT_LINE('Nothing older than '||v_ret||'d to purge; no-op.');
  ELSE
    DBMS_STATS.PURGE_STATS(before_timestamp => v_before);
    DBMS_OUTPUT.PUT_LINE('KEYVAL stats_history_purged=1');
    DBMS_OUTPUT.PUT_LINE('Purged optimizer stats history older than '||TO_CHAR(v_before)||'.');
  END IF;
END;
/

PROMPT === Stats history AFTER (postcheck) — DBMS_STATS ===
SET HEADING OFF
SELECT 'KEYVAL stats_retention_days=' || TO_CHAR(DBMS_STATS.GET_STATS_HISTORY_RETENTION) FROM dual;
SELECT 'KEYVAL stats_oldest_available=' ||
       NVL(TO_CHAR(CAST(DBMS_STATS.GET_STATS_HISTORY_AVAILABILITY AS DATE),'YYYY-MM-DD'),'NONE') FROM dual;
SET HEADING ON

PROMPT === stats_history_purge.sql complete ===
