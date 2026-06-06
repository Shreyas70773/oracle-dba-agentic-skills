-- password_verify_function.sql
-- TIER: T2 | REVERSIBLE | install/refresh a password complexity verify function
-- Run via: connect_db urac pwverify-install "DEFINE ...
--          @sql/password_verify_function.sql"  (SQLcl saved connection dba_ai_conn)
--
-- Caller DEFINEs before running:
--   DEFINE VERIFY_FUNC = <function name>   (default ODB_VERIFY_PASSWORD)
--   DEFINE MIN_LENGTH  = <int>             (default 12)
--
-- Behaviour:
--   * CREATE OR REPLACE the named PL/SQL verify function in the connecting schema's
--     scope (must be a privileged security schema, granted out of band — NOT SYS).
--     CREATE OR REPLACE is inherently idempotent: re-running refreshes the body.
--   * The function enforces: min length, at least one upper/lower/digit/special char,
--     differs from username, and differs sufficiently from the old password.
--   * Attaching it to a profile is done by profile_apply.sql with
--     PASSWORD_VERIFY_FUNC=<VERIFY_FUNC>; this script only installs the function.
-- Reverse: set the profile's PASSWORD_VERIFY_FUNCTION back to NULL/DEFAULT (T2) via
--   profile_apply.sql, and/or DROP FUNCTION (covered as the T3 escalation in runbooks).
--
-- 19c & 23ai: function body below uses only portable SQL/PLSQL (no ORA12C_* dependency
-- so it works identically on both). 23ai ships hardened default verifiers; see
-- version-notes for choosing the built-in vs this custom one.
-- No SYS/SYSTEM. No plaintext creds.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

-- Validate the function name (defence-in-depth; it is concatenated into DDL below).
DECLARE
  fn VARCHAR2(128) := UPPER(TRIM('&VERIFY_FUNC'));
BEGIN
  IF NOT REGEXP_LIKE(fn, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20020, 'invalid VERIFY_FUNC name: '||fn);
  END IF;
END;
/

CREATE OR REPLACE FUNCTION &VERIFY_FUNC
  ( username     IN VARCHAR2
  , password     IN VARCHAR2
  , old_password IN VARCHAR2 )
  RETURN BOOLEAN
IS
  c_min_len CONSTANT PLS_INTEGER := &MIN_LENGTH;
  differ    PLS_INTEGER;
BEGIN
  -- 1. Not null / minimum length
  IF password IS NULL THEN
    RAISE_APPLICATION_ERROR(-20021, 'Password may not be null.');
  END IF;
  IF LENGTH(password) < c_min_len THEN
    RAISE_APPLICATION_ERROR(-20022, 'Password must be at least '||c_min_len||' characters long.');
  END IF;

  -- 2. Must not equal or contain the username (case-insensitive)
  IF UPPER(password) = UPPER(username)
     OR INSTR(UPPER(password), UPPER(username)) > 0 THEN
    RAISE_APPLICATION_ERROR(-20023, 'Password must not contain the username.');
  END IF;

  -- 3. Character classes: upper, lower, digit, special
  IF NOT REGEXP_LIKE(password, '[A-Z]') THEN
    RAISE_APPLICATION_ERROR(-20024, 'Password must contain at least one uppercase letter.');
  END IF;
  IF NOT REGEXP_LIKE(password, '[a-z]') THEN
    RAISE_APPLICATION_ERROR(-20025, 'Password must contain at least one lowercase letter.');
  END IF;
  IF NOT REGEXP_LIKE(password, '[0-9]') THEN
    RAISE_APPLICATION_ERROR(-20026, 'Password must contain at least one digit.');
  END IF;
  IF NOT REGEXP_LIKE(password, '[^A-Za-z0-9]') THEN
    RAISE_APPLICATION_ERROR(-20027, 'Password must contain at least one special character.');
  END IF;

  -- 4. Must differ from the old password by at least 3 characters (when changing)
  IF old_password IS NOT NULL THEN
    IF password = old_password THEN
      RAISE_APPLICATION_ERROR(-20028, 'New password must differ from the old password.');
    END IF;
    differ := ABS(LENGTH(password) - LENGTH(old_password));
    FOR i IN 1 .. LEAST(LENGTH(password), LENGTH(old_password)) LOOP
      IF SUBSTR(password, i, 1) <> SUBSTR(old_password, i, 1) THEN
        differ := differ + 1;
      END IF;
    END LOOP;
    IF differ < 3 THEN
      RAISE_APPLICATION_ERROR(-20029, 'New password must differ from the old by at least 3 characters.');
    END IF;
  END IF;

  RETURN TRUE;
END;
/
SHOW ERRORS FUNCTION &VERIFY_FUNC

-- Confirm the function compiled VALID (greppable for postcheck).
PROMPT === verify function status ===
SET HEADING OFF
SELECT 'KEYVAL verify_func='||object_name||' status='||status
FROM   user_objects
WHERE  object_type = 'FUNCTION' AND object_name = UPPER('&VERIFY_FUNC');
SET HEADING ON

PROMPT === password_verify_function.sql complete ===
