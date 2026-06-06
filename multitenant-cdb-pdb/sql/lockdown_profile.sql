-- TIER: T2 | REVERSIBLE | create/alter a PDB lockdown profile (DISABLE rules)
-- Run via: connect_db multitenant lockdown "@sql/lockdown_profile.sql"
--          MUST run while connected to CDB$ROOT (lockdown profiles are CDB-level).
--
-- Caller DEFINEs before running:
--   DEFINE PROFILE   = <lockdown_profile_name>     (e.g. ODB_PDB_LOCKDOWN)
--   DEFINE RULES     = <FEATURE1,FEATURE2,...>     (features/options to DISABLE,
--                       e.g. ALTER_SYSTEM,OS_ACCESS,NETWORK_ACCESS)
--   DEFINE LD_ACTION = APPLY | DROP_RULE           (APPLY=add DISABLE rules; DROP_RULE=remove them)
--
-- Behaviour (idempotent):
--   * APPLY: CREATE LOCKDOWN PROFILE <p> if absent (NOOP if present), then for each
--            rule, ALTER LOCKDOWN PROFILE <p> DISABLE STATEMENT/OPTION/FEATURE = (<rule>)
--            — already-present rule -> skipped (NOOP).
--   * DROP_RULE: ALTER LOCKDOWN PROFILE <p> ... CLEAR for each rule that exists.
--   The script does NOT drop the whole profile and does NOT assign it to a PDB
--   (assignment is ALTER SYSTEM SET PDB_LOCKDOWN=<p> inside the target PDB, done by
--   the wrapper's --assign-pdb step so it is logged/postchecked separately).
--
-- Reversible: DROP_RULE / re-running with the prior rule set restores state. Removing
-- the whole profile (DROP LOCKDOWN PROFILE) is more disruptive and lives in
-- runbooks.md#lockdown-drop. Lockdown profiles exist in 19c and 23ai; 23ai adds
-- new disable-able features (e.g. extra options) — see version-notes.md.
--
-- NOTE: rule grammar differs by category. This script treats common high-level
-- features (ALTER_SYSTEM, OS_ACCESS, NETWORK_ACCESS, JAVA_RUNTIME, USER_PASSWORD_VERIFIERS,
-- COMMON_USER_CONNECT) as FEATURE-class DISABLE rules, which is the portable form.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_prof   VARCHAR2(128) := UPPER('&PROFILE');
  v_rules  VARCHAR2(2000):= UPPER('&RULES');
  v_action VARCHAR2(16)  := UPPER('&LD_ACTION');
  v_exists INTEGER;
  v_rest   VARCHAR2(2000) := v_rules;
  v_pos    PLS_INTEGER;
  v_rule   VARCHAR2(128);
  v_rcnt   INTEGER;

  PROCEDURE apply_rule(p_rule VARCHAR2) IS
  BEGIN
    SELECT COUNT(*) INTO v_rcnt
    FROM   dba_lockdown_profiles
    WHERE  lockdown_profile_name = v_prof
    AND    UPPER(rule_type) = 'FEATURE'
    AND    UPPER(rule) = p_rule;
    IF v_rcnt > 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: rule '||p_rule||' already in profile '||v_prof||'.');
    ELSE
      EXECUTE IMMEDIATE 'ALTER LOCKDOWN PROFILE "'||v_prof||'" DISABLE FEATURE = ('''||p_rule||''')';
      DBMS_OUTPUT.PUT_LINE('OK: DISABLE FEATURE '||p_rule||' added to '||v_prof||'.');
    END IF;
  END;

  PROCEDURE clear_rule(p_rule VARCHAR2) IS
  BEGIN
    SELECT COUNT(*) INTO v_rcnt
    FROM   dba_lockdown_profiles
    WHERE  lockdown_profile_name = v_prof
    AND    UPPER(rule) = p_rule;
    IF v_rcnt = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: rule '||p_rule||' not present in '||v_prof||'.');
    ELSE
      EXECUTE IMMEDIATE 'ALTER LOCKDOWN PROFILE "'||v_prof||'" CLEAR FEATURE = ('''||p_rule||''')';
      DBMS_OUTPUT.PUT_LINE('OK: cleared FEATURE '||p_rule||' from '||v_prof||'.');
    END IF;
  END;
BEGIN
  IF v_action = 'APPLY' THEN
    SELECT COUNT(DISTINCT lockdown_profile_name) INTO v_exists
    FROM   dba_lockdown_profiles WHERE lockdown_profile_name = v_prof;
    IF v_exists = 0 THEN
      EXECUTE IMMEDIATE 'CREATE LOCKDOWN PROFILE "'||v_prof||'"';
      DBMS_OUTPUT.PUT_LINE('OK: created lockdown profile '||v_prof||'.');
    ELSE
      DBMS_OUTPUT.PUT_LINE('INFO: lockdown profile '||v_prof||' exists; reconciling rules.');
    END IF;
  ELSIF v_action <> 'DROP_RULE' THEN
    RAISE_APPLICATION_ERROR(-20020, 'LD_ACTION must be APPLY or DROP_RULE');
  END IF;

  LOOP
    EXIT WHEN v_rest IS NULL OR LENGTH(v_rest) = 0;
    v_pos := INSTR(v_rest, ',');
    IF v_pos = 0 THEN v_rule := TRIM(v_rest); v_rest := NULL;
    ELSE v_rule := TRIM(SUBSTR(v_rest, 1, v_pos - 1)); v_rest := SUBSTR(v_rest, v_pos + 1);
    END IF;
    IF v_action = 'APPLY' THEN apply_rule(v_rule); ELSE clear_rule(v_rule); END IF;
  END LOOP;
END;
/

-- Echo the profile's rules for the operator / postcheck.
COLUMN lockdown_profile_name FORMAT A24 HEADING 'PROFILE'
COLUMN rule_type FORMAT A10
COLUMN rule      FORMAT A24
COLUMN status    FORMAT A8
SELECT lockdown_profile_name, rule_type, rule, status
FROM   dba_lockdown_profiles
WHERE  lockdown_profile_name = UPPER('&PROFILE')
ORDER  BY rule_type, rule;
