-- profile_apply.sql
-- TIER: T2 | REVERSIBLE | idempotent CREATE-or-ALTER of a password/resource PROFILE
-- Run via: connect_db urac profile-apply "DEFINE ...
--          @sql/profile_apply.sql"  (SQLcl saved connection dba_ai_conn)
--
-- Caller DEFINEs before running:
--   DEFINE PROFILE_NAME          = <profile name>
--   DEFINE FAILED_LOGIN_ATTEMPTS = <int|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_LIFE_TIME    = <days|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_REUSE_MAX    = <int|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_REUSE_TIME   = <days|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_LOCK_TIME    = <days|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_GRACE_TIME   = <days|UNLIMITED|DEFAULT>
--   DEFINE PASSWORD_VERIFY_FUNC  = <function name|NULL|DEFAULT>
--   DEFINE SESSIONS_PER_USER     = <int|UNLIMITED|DEFAULT>
--   DEFINE INACTIVE_ACCOUNT_TIME = <days|UNLIMITED|DEFAULT>   (19c+; ignore on older)
--
-- Behaviour:
--   * If the profile does NOT exist -> CREATE PROFILE with the given limits.
--   * If it EXISTS -> ALTER PROFILE for each limit that DIFFERS (idempotent: limits
--     that already match are skipped; an all-matching profile is a NOOP).
-- Reverse: re-apply prior values, or drop with profile_drop.sql (T2/T3 per assignment).
--
-- No SYS/SYSTEM. No plaintext creds. Validated for Oracle 19c and 23ai (see
-- version-notes for 23ai default-profile hardening deltas).

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  p_name   VARCHAR2(128) := UPPER(TRIM('&PROFILE_NAME'));
  v_exists INTEGER;
  v_changes INTEGER := 0;

  -- Apply one resource limit if it differs from the stored value. Resource names are
  -- from a fixed whitelist (no injection); values are validated as int/UNLIMITED/DEFAULT.
  PROCEDURE apply_limit(p_res IN VARCHAR2, p_val IN VARCHAR2) IS
    v_cur  VARCHAR2(40);
    v_want VARCHAR2(40) := UPPER(TRIM(p_val));
  BEGIN
    IF v_want IS NULL OR v_want = 'SKIP' THEN RETURN; END IF;
    IF p_res NOT IN ('FAILED_LOGIN_ATTEMPTS','PASSWORD_LIFE_TIME','PASSWORD_REUSE_MAX',
                     'PASSWORD_REUSE_TIME','PASSWORD_LOCK_TIME','PASSWORD_GRACE_TIME',
                     'PASSWORD_VERIFY_FUNCTION','SESSIONS_PER_USER','INACTIVE_ACCOUNT_TIME') THEN
      RAISE_APPLICATION_ERROR(-20010, 'illegal resource name: '||p_res);
    END IF;
    -- For PASSWORD_VERIFY_FUNCTION the value is a function identifier / NULL / DEFAULT.
    IF p_res = 'PASSWORD_VERIFY_FUNCTION' THEN
      IF v_want NOT IN ('NULL','DEFAULT') AND NOT REGEXP_LIKE(v_want, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
        RAISE_APPLICATION_ERROR(-20011, 'invalid verify function name: '||v_want);
      END IF;
    ELSE
      IF v_want NOT IN ('UNLIMITED','DEFAULT') AND NOT REGEXP_LIKE(v_want, '^[0-9]+(\.[0-9]+)?$') THEN
        RAISE_APPLICATION_ERROR(-20012, 'invalid limit value for '||p_res||': '||v_want);
      END IF;
    END IF;

    BEGIN
      SELECT limit INTO v_cur FROM dba_profiles
       WHERE profile = p_name AND resource_name = p_res;
    EXCEPTION WHEN NO_DATA_FOUND THEN v_cur := NULL; END;

    IF v_cur IS NULL OR UPPER(v_cur) <> v_want THEN
      EXECUTE IMMEDIATE 'ALTER PROFILE "'||p_name||'" LIMIT '||p_res||' '||v_want;
      v_changes := v_changes + 1;
      DBMS_OUTPUT.PUT_LINE('OK: '||p_name||' '||p_res||' '||NVL(v_cur,'<unset>')||' -> '||v_want);
    END IF;
  END apply_limit;

BEGIN
  IF NOT REGEXP_LIKE(p_name, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20013, 'invalid PROFILE_NAME: '||p_name);
  END IF;

  SELECT COUNT(DISTINCT profile) INTO v_exists FROM dba_profiles WHERE profile = p_name;
  IF v_exists = 0 THEN
    -- Create a bare profile, then ALTER each limit (keeps one code path for limits).
    EXECUTE IMMEDIATE 'CREATE PROFILE "'||p_name||'" LIMIT SESSIONS_PER_USER DEFAULT';
    DBMS_OUTPUT.PUT_LINE('OK: created profile '||p_name||'.');
    v_changes := v_changes + 1;
  END IF;

  apply_limit('FAILED_LOGIN_ATTEMPTS',    '&FAILED_LOGIN_ATTEMPTS');
  apply_limit('PASSWORD_LIFE_TIME',       '&PASSWORD_LIFE_TIME');
  apply_limit('PASSWORD_REUSE_MAX',       '&PASSWORD_REUSE_MAX');
  apply_limit('PASSWORD_REUSE_TIME',      '&PASSWORD_REUSE_TIME');
  apply_limit('PASSWORD_LOCK_TIME',       '&PASSWORD_LOCK_TIME');
  apply_limit('PASSWORD_GRACE_TIME',      '&PASSWORD_GRACE_TIME');
  apply_limit('PASSWORD_VERIFY_FUNCTION', '&PASSWORD_VERIFY_FUNC');
  apply_limit('SESSIONS_PER_USER',        '&SESSIONS_PER_USER');
  apply_limit('INACTIVE_ACCOUNT_TIME',    '&INACTIVE_ACCOUNT_TIME');

  IF v_changes = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: profile '||p_name||' already matches desired limits.');
  END IF;
END;
/

PROMPT === effective limits for &PROFILE_NAME ===
COLUMN resource_name FORMAT A28
COLUMN limit         FORMAT A30
SELECT resource_name, limit
FROM   dba_profiles
WHERE  profile = UPPER('&PROFILE_NAME')
  AND  resource_type = 'PASSWORD'
ORDER  BY resource_name;

PROMPT === profile_apply.sql complete ===
