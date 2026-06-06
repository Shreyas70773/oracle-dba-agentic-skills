-- set_server_alert_threshold.sql
-- TIER: T2 | REVERSIBLE | sets ONE in-DB Server-Generated Alert threshold (idempotent)
-- Run via SQLcl saved connection dba_ai_conn by monitoring_template_setup.sh/.ps1 ONLY when
-- --execute was supplied. Covers L2 task "Monitoring template / metric extension setup".
-- Runs on Oracle 19c and 23ai, Enterprise Edition. No secrets.
--
-- This is the MUTATING half of the metric-extension setup. It calls
-- DBMS_SERVER_ALERT.SET_THRESHOLD for one metric. It is REVERSIBLE: re-running with the
-- old values (or warning/critical NULL) restores the prior state. It is IDEMPOTENT: if the
-- target metric already has exactly the requested warning/critical values it emits
-- KEYVAL applied=noop and changes nothing.
--
-- Caller passes positional args via SQLcl:  @set_server_alert_threshold.sql <METRIC_ID> <WARN> <CRIT> <OBSERVATION_PERIOD> <CONSEC_OCC> <OBJECT_TYPE> <OBJECT_NAME>
--   &1 METRIC_ID            numeric DBMS_SERVER_ALERT metric constant (e.g. 9=TABLESPACE_PCT_FULL)
--   &2 WARN                 warning value (operator is GE for these metrics)
--   &3 CRIT                 critical value
--   &4 OBSERVATION_PERIOD   minutes between evaluations (e.g. 1)
--   &5 CONSEC_OCC           consecutive occurrences before alerting (e.g. 1)
--   &6 OBJECT_TYPE          DBMS_SERVER_ALERT object-type constant (e.g. 7=OBJECT_TYPE_TABLESPACE, 1=SYSTEM)
--   &7 OBJECT_NAME          object name (tablespace name) or the literal word NULL for instance-wide

SET FEEDBACK OFF
SET HEADING OFF
SET VERIFY OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE metric_id = &1
DEFINE warn_val  = "&2"
DEFINE crit_val  = "&3"
DEFINE obs_period = &4
DEFINE consec     = &5
DEFINE obj_type   = &6
DEFINE obj_name   = "&7"

DECLARE
  l_metric_id   PLS_INTEGER := &metric_id;
  l_warn        VARCHAR2(64) := '&warn_val';
  l_crit        VARCHAR2(64) := '&crit_val';
  l_obs         PLS_INTEGER := &obs_period;
  l_consec      PLS_INTEGER := &consec;
  l_obj_type    PLS_INTEGER := &obj_type;
  l_obj_name    VARCHAR2(128) := '&obj_name';
  l_cur_warn    VARCHAR2(64);
  l_cur_crit    VARCHAR2(64);
  l_cur_wop     PLS_INTEGER;
  l_cur_cop     PLS_INTEGER;
  l_cur_obs     PLS_INTEGER;
  l_cur_consec  PLS_INTEGER;
  l_inst        VARCHAR2(64);
BEGIN
  IF UPPER(l_obj_name) = 'NULL' THEN l_obj_name := NULL; END IF;

  -- Read current threshold (if any) so we can be idempotent and reversible.
  BEGIN
    DBMS_SERVER_ALERT.GET_THRESHOLD(
      metrics_id              => l_metric_id,
      warning_operator        => l_cur_wop,
      warning_value           => l_cur_warn,
      critical_operator       => l_cur_cop,
      critical_value          => l_cur_crit,
      observation_period      => l_cur_obs,
      consecutive_occurrences => l_cur_consec,
      instance_name           => NULL,
      object_type             => l_obj_type,
      object_name             => l_obj_name);
  EXCEPTION WHEN OTHERS THEN
    l_cur_warn := NULL; l_cur_crit := NULL;
  END;

  IF NVL(l_cur_warn,'~') = NVL(l_warn,'~')
     AND NVL(l_cur_crit,'~') = NVL(l_crit,'~') THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL applied=noop metric_id=' || l_metric_id
      || ' object=' || NVL(l_obj_name,'SYSTEM')
      || ' warn=' || NVL(l_cur_warn,'NULL') || ' crit=' || NVL(l_cur_crit,'NULL'));
    RETURN;
  END IF;

  -- Apply. Operator GE is correct for percent-full / lag style metrics used here.
  DBMS_SERVER_ALERT.SET_THRESHOLD(
    metrics_id              => l_metric_id,
    warning_operator        => DBMS_SERVER_ALERT.OPERATOR_GE,
    warning_value           => l_warn,
    critical_operator       => DBMS_SERVER_ALERT.OPERATOR_GE,
    critical_value          => l_crit,
    observation_period      => l_obs,
    consecutive_occurrences => l_consec,
    instance_name           => NULL,
    object_type             => l_obj_type,
    object_name             => l_obj_name);

  DBMS_OUTPUT.PUT_LINE('KEYVAL applied=ok metric_id=' || l_metric_id
    || ' object=' || NVL(l_obj_name,'SYSTEM')
    || ' old_warn=' || NVL(l_cur_warn,'NULL') || ' old_crit=' || NVL(l_cur_crit,'NULL')
    || ' new_warn=' || NVL(l_warn,'NULL') || ' new_crit=' || NVL(l_crit,'NULL'));
END;
/

PROMPT === set_server_alert_threshold.sql complete ===
