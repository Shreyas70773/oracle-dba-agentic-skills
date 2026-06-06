-- TIER: T2 | REVERSIBLE | create a database user (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/create_user.sh / .ps1 via connect_db (DEFINE + @this).
--
-- Caller DEFINEs before running:
--   DEFINE NEW_USER     = <username>                  (validated by the wrapper)
--   DEFINE DEF_TS       = <default_tablespace>        (e.g. USERS)
--   DEFINE TEMP_TS      = <temp_tablespace>           (e.g. TEMP)
--   DEFINE QUOTA        = <quota>                     (e.g. UNLIMITED or 100M; '' => none)
--   DEFINE PROFILE      = <profile>                   (e.g. DEFAULT or an app profile)
--   DEFINE AUTHTYPE     = WALLET | EXTERNAL | GLOBAL  (how the account authenticates)
--   DEFINE EXTNAME      = <external/global name>      (DN for GLOBAL; OS name for EXTERNAL; '' otherwise)
--
-- SECURITY: this script NEVER sets a plaintext password. The account is created
--   either WALLET-backed (no password material here), EXTERNALLY identified, or
--   GLOBALLY identified. Initial password material, if any, is provisioned out of
--   band from the Oracle Wallet / external password store. (See references/runbooks
--   for the rare interactive case.)
--
-- Behaviour:
--   * If the user already EXISTS -> no-op (prints NOOP, exit 0). Idempotent.
--   * Otherwise CREATE USER with the requested authentication clause, then apply
--     default/temporary tablespace, quota and profile.
--
-- Versions: CREATE USER core syntax is stable across 19c and 23ai. 23ai adds
--   schema-only / no-auth accounts (NO AUTHENTICATION) and developer roles; this
--   script uses the portable EXTERNAL/GLOBAL/wallet forms that run on both.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt        INTEGER;
  v_user       VARCHAR2(128) := UPPER('&NEW_USER');
  v_def_ts     VARCHAR2(128) := UPPER('&DEF_TS');
  v_temp_ts    VARCHAR2(128) := UPPER('&TEMP_TS');
  v_quota      VARCHAR2(64)  := '&QUOTA';
  v_profile    VARCHAR2(128) := UPPER('&PROFILE');
  v_authtype   VARCHAR2(16)  := UPPER('&AUTHTYPE');
  v_extname    VARCHAR2(1024):= '&EXTNAME';
  v_auth_clause VARCHAR2(2000);
  v_ddl        VARCHAR2(4000);
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_users WHERE username = v_user;
  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: user '||v_user||' already exists.');
    RETURN;
  END IF;

  -- Build a wallet/external/global authentication clause. No plaintext password.
  CASE v_authtype
    WHEN 'EXTERNAL' THEN
      IF v_extname IS NULL OR v_extname = '' THEN
        v_auth_clause := 'IDENTIFIED EXTERNALLY';
      ELSE
        v_auth_clause := 'IDENTIFIED EXTERNALLY AS '''||v_extname||'''';
      END IF;
    WHEN 'GLOBAL' THEN
      v_auth_clause := 'IDENTIFIED GLOBALLY AS '''||v_extname||'''';
    ELSE
      -- WALLET (default): externally identified; the secret lives in the wallet.
      v_auth_clause := 'IDENTIFIED EXTERNALLY';
  END CASE;

  v_ddl := 'CREATE USER "'||v_user||'" '||v_auth_clause;
  IF v_def_ts  IS NOT NULL AND v_def_ts  <> '' THEN v_ddl := v_ddl||' DEFAULT TABLESPACE "'||v_def_ts||'"'; END IF;
  IF v_temp_ts IS NOT NULL AND v_temp_ts <> '' THEN v_ddl := v_ddl||' TEMPORARY TABLESPACE "'||v_temp_ts||'"'; END IF;
  IF v_quota   IS NOT NULL AND v_quota   <> '' THEN
    IF UPPER(v_quota) = 'UNLIMITED' THEN
      v_ddl := v_ddl||' QUOTA UNLIMITED ON "'||NVL(v_def_ts,'USERS')||'"';
    ELSE
      v_ddl := v_ddl||' QUOTA '||v_quota||' ON "'||NVL(v_def_ts,'USERS')||'"';
    END IF;
  END IF;
  IF v_profile IS NOT NULL AND v_profile <> '' THEN v_ddl := v_ddl||' PROFILE "'||v_profile||'"'; END IF;
  -- Created locked by default; access is granted/unlocked by the access-request flow.
  v_ddl := v_ddl||' ACCOUNT LOCK';

  EXECUTE IMMEDIATE v_ddl;
  DBMS_OUTPUT.PUT_LINE('OK: created user '||v_user||' ('||v_authtype||' auth, account LOCK).');
END;
/

-- Echo the resulting account state for the operator / postcheck.
COLUMN username           FORMAT A30
COLUMN account_status     FORMAT A20
COLUMN default_tablespace FORMAT A20
COLUMN temporary_tablespace FORMAT A20 HEADING 'TEMP_TS'
COLUMN profile            FORMAT A20
SELECT username, account_status, default_tablespace, temporary_tablespace, profile
FROM   dba_users
WHERE  username = UPPER('&NEW_USER');
