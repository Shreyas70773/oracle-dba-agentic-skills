-- baseline_param_apply.sql
-- TIER: T2 | REVERSIBLE | apply a single security baseline initialization parameter
-- Run via SQLcl saved connection dba_ai_conn (DEFINEs supplied by the wrapper):
--   DEFINE PARAM_NAME=sec_max_failed_login_attempts
--   DEFINE PARAM_VALUE=3
--   DEFINE PARAM_SCOPE=BOTH        (BOTH | SPFILE | MEMORY)
--   @baseline_param_apply.sql
-- Runs on Oracle 19c and 23ai EE. No secrets. Idempotent: if the current value already
-- equals the desired value (and scope allows in-memory comparison) it reports NOOP and
-- changes nothing. Reversible: the prior value is printed (PRIORVALUE=...) BEFORE the
-- change so the wrapper records it for rollback (re-run with the prior value).
--
-- Only an ALLOW-LISTED set of demonstrably-reversible security parameters is permitted;
-- anything else raises an error (structural / risky params belong in a runbook).

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE PARAM_NAME  = sec_max_failed_login_attempts
DEFINE PARAM_VALUE = 3
DEFINE PARAM_SCOPE = BOTH

DECLARE
  v_name   VARCHAR2(128) := LOWER('&PARAM_NAME');
  v_value  VARCHAR2(256) := '&PARAM_VALUE';
  v_scope  VARCHAR2(16)  := UPPER('&PARAM_SCOPE');
  v_cur    VARCHAR2(4000);
  v_allowed BOOLEAN := FALSE;
  v_quoted BOOLEAN := FALSE;
  TYPE t_list IS TABLE OF VARCHAR2(128);
  -- Allow-list of reversible, non-structural security parameters.
  v_ok t_list := t_list(
    'sec_case_sensitive_logon','sec_max_failed_login_attempts',
    'sec_protocol_error_further_action','sec_protocol_error_trace_action',
    'sql92_security','remote_os_authent','os_authent_prefix',
    'audit_sys_operations','o7_dictionary_accessibility','resource_limit',
    'global_names','remote_login_passwordfile');
BEGIN
  FOR i IN 1 .. v_ok.COUNT LOOP
    IF v_ok(i) = v_name THEN v_allowed := TRUE; EXIT; END IF;
  END LOOP;
  IF NOT v_allowed THEN
    RAISE_APPLICATION_ERROR(-20020,
      'Parameter '||v_name||' is not in the reversible baseline allow-list. '||
      'Structural/risky parameters must be changed via a runbook.');
  END IF;
  IF v_scope NOT IN ('BOTH','SPFILE','MEMORY') THEN
    RAISE_APPLICATION_ERROR(-20021, 'PARAM_SCOPE must be BOTH, SPFILE or MEMORY.');
  END IF;

  BEGIN
    SELECT value INTO v_cur FROM v$parameter WHERE name = v_name;
  EXCEPTION WHEN NO_DATA_FOUND THEN v_cur := NULL; END;

  DBMS_OUTPUT.PUT_LINE('KEYVAL PARAM='||v_name);
  DBMS_OUTPUT.PUT_LINE('KEYVAL PRIORVALUE='||NVL(v_cur,'<null>'));

  -- Idempotency: skip if the running value already matches (string compare).
  IF v_scope <> 'SPFILE' AND v_cur IS NOT NULL
     AND UPPER(v_cur) = UPPER(v_value) THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL APPLY=NOOP_ALREADY_SET');
    RETURN;
  END IF;

  -- Numeric values are written unquoted; non-numeric values are single-quoted.
  v_quoted := NOT REGEXP_LIKE(v_value, '^-?[0-9]+$');
  IF v_quoted THEN
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET '||v_name||'='''||v_value||''' SCOPE='||v_scope;
  ELSE
    EXECUTE IMMEDIATE 'ALTER SYSTEM SET '||v_name||'='||v_value||' SCOPE='||v_scope;
  END IF;
  DBMS_OUTPUT.PUT_LINE('KEYVAL APPLY=DONE NEWVALUE='||v_value||' SCOPE='||v_scope);
END;
/

PROMPT === baseline_param_apply.sql complete ===
