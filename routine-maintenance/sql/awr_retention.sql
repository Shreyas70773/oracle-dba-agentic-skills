-- awr_retention.sql
-- TIER: T2 | REVERSIBLE | AWR snapshot interval/retention management + manual snapshot
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE AWR_ACTION=settings DEFINE AWR_RETENTION_DAYS=14 DEFINE AWR_INTERVAL_MIN=30  then @awr_retention.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- REQUIRES Diagnostic Pack licensing (AWR). On a physical standby AWR is read from the
-- primary; run snapshot/settings changes on the PRIMARY only.
--
-- Reversible/low-blast-radius: MODIFY_SNAPSHOT_SETTINGS changes the retention window
-- and snapshot interval; to reverse, set the prior values back. CREATE_SNAPSHOT just
-- adds one snapshot (additive). Neither drops data destructively (dropping a snapshot
-- RANGE is out of scope here -> runbook).
--
-- Idempotent: if current retention/interval already equal the requested values, the
-- MODIFY call is skipped (no-op). CREATE_SNAPSHOT is additive and always safe.
--
-- DEFINE AWR_ACTION          settings | snapshot   (default settings)
-- DEFINE AWR_RETENTION_DAYS   desired retention in DAYS (settings action; e.g. 14)
-- DEFINE AWR_INTERVAL_MIN     desired snapshot interval in MINUTES (settings action; e.g. 30)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE AWR_ACTION        = settings
DEFINE AWR_RETENTION_DAYS = 14
DEFINE AWR_INTERVAL_MIN   = 30

PROMPT === Current AWR settings BEFORE — DBA_HIST_WR_CONTROL ===
COLUMN snap_interval_min  FORMAT 99999990
COLUMN retention_days     FORMAT 99999990
SELECT EXTRACT(DAY FROM snap_interval)*1440
        + EXTRACT(HOUR FROM snap_interval)*60
        + EXTRACT(MINUTE FROM snap_interval)             AS snap_interval_min,
       EXTRACT(DAY FROM retention)                       AS retention_days
FROM   dba_hist_wr_control
WHERE  dbid = (SELECT dbid FROM v$database);

DECLARE
  v_action     VARCHAR2(16) := LOWER('&&AWR_ACTION');
  v_ret_days   NUMBER       := TO_NUMBER('&&AWR_RETENTION_DAYS');
  v_int_min    NUMBER       := TO_NUMBER('&&AWR_INTERVAL_MIN');
  v_cur_ret    NUMBER;
  v_cur_int    NUMBER;
  v_snap       NUMBER;
BEGIN
  IF v_action = 'snapshot' THEN
    v_snap := DBMS_WORKLOAD_REPOSITORY.CREATE_SNAPSHOT();
    DBMS_OUTPUT.PUT_LINE('KEYVAL awr_snapshot_created=' || TO_CHAR(v_snap));
    RETURN;
  END IF;

  -- settings action
  SELECT EXTRACT(DAY FROM retention),
         EXTRACT(DAY FROM snap_interval)*1440 + EXTRACT(HOUR FROM snap_interval)*60
           + EXTRACT(MINUTE FROM snap_interval)
    INTO v_cur_ret, v_cur_int
    FROM dba_hist_wr_control WHERE dbid = (SELECT dbid FROM v$database);

  IF v_cur_ret = v_ret_days AND v_cur_int = v_int_min THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL awr_settings_changed=0');
    DBMS_OUTPUT.PUT_LINE('AWR retention/interval already at desired values; no-op.');
  ELSE
    -- retention + interval are expressed in MINUTES by the API.
    DBMS_WORKLOAD_REPOSITORY.MODIFY_SNAPSHOT_SETTINGS(
      retention => v_ret_days * 24 * 60,
      interval  => v_int_min);
    DBMS_OUTPUT.PUT_LINE('KEYVAL awr_settings_changed=1');
    DBMS_OUTPUT.PUT_LINE('AWR set retention='||v_ret_days||'d interval='||v_int_min||'min');
  END IF;
END;
/

PROMPT === AWR settings AFTER (postcheck) — DBA_HIST_WR_CONTROL ===
SELECT EXTRACT(DAY FROM snap_interval)*1440
        + EXTRACT(HOUR FROM snap_interval)*60
        + EXTRACT(MINUTE FROM snap_interval)             AS snap_interval_min,
       EXTRACT(DAY FROM retention)                       AS retention_days
FROM   dba_hist_wr_control
WHERE  dbid = (SELECT dbid FROM v$database);

PROMPT === awr_retention.sql complete ===
