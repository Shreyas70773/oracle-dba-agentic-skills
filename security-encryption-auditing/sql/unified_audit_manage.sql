-- unified_audit_manage.sql
-- TIER: T2 | REVERSIBLE | enable/disable a named Unified Audit policy (idempotent)
-- Run via SQLcl saved connection dba_ai_conn (DEFINEs supplied by the wrapper):
--   DEFINE POLICY=ORA_SECURECONFIG
--   DEFINE AU_ACTION=ENABLE | DISABLE
--   @unified_audit_manage.sql
-- Runs on Oracle 19c and 23ai EE. No secrets. Reversible: AUDIT POLICY / NOAUDIT
-- POLICY are exact inverses. Idempotent:
--   ENABLE  : if the policy is already enabled -> no-op.
--   DISABLE : if the policy is not enabled     -> no-op.
-- Only manages auditing CONFIGURATION; never touches data. Oracle-predefined
-- starter policies (ORA_SECURECONFIG, ORA_LOGON_FAILURES, ORA_ACCOUNT_MGMT,
-- ORA_DATABASE_PARAMETER) exist on both releases. Custom policies must be CREATEd
-- by an operator first (see references/runbooks.md#unified-audit) — this script
-- only enables/disables an already-defined policy.

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE POLICY    = ORA_SECURECONFIG
DEFINE AU_ACTION = ENABLE

DECLARE
  v_policy   VARCHAR2(128) := UPPER('&POLICY');
  v_action   VARCHAR2(16)  := UPPER('&AU_ACTION');
  v_defined  PLS_INTEGER;
  v_enabled  PLS_INTEGER;
BEGIN
  SELECT COUNT(DISTINCT policy_name) INTO v_defined
  FROM   audit_unified_policies WHERE policy_name = v_policy;
  IF v_defined = 0 THEN
    RAISE_APPLICATION_ERROR(-20010,
      'Audit policy ' || v_policy || ' is not defined. CREATE it first (see runbook #unified-audit).');
  END IF;

  SELECT COUNT(*) INTO v_enabled
  FROM   audit_unified_enabled_policies WHERE policy_name = v_policy;

  IF v_action = 'ENABLE' THEN
    IF v_enabled > 0 THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL policy_' || v_policy || '=NOOP_ALREADY_ENABLED');
    ELSE
      EXECUTE IMMEDIATE 'AUDIT POLICY ' || DBMS_ASSERT.ENQUOTE_NAME(v_policy, FALSE);
      DBMS_OUTPUT.PUT_LINE('KEYVAL policy_' || v_policy || '=ENABLED');
    END IF;
  ELSIF v_action = 'DISABLE' THEN
    IF v_enabled = 0 THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL policy_' || v_policy || '=NOOP_ALREADY_DISABLED');
    ELSE
      EXECUTE IMMEDIATE 'NOAUDIT POLICY ' || DBMS_ASSERT.ENQUOTE_NAME(v_policy, FALSE);
      DBMS_OUTPUT.PUT_LINE('KEYVAL policy_' || v_policy || '=DISABLED');
    END IF;
  ELSE
    RAISE_APPLICATION_ERROR(-20011, 'AU_ACTION must be ENABLE or DISABLE, got: ' || v_action);
  END IF;
END;
/

PROMPT === unified_audit_manage.sql complete ===
