-- TIER: T2 | REVERSIBLE | remediate a single expired account (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/expired_accounts.sh / .ps1 (remediate subcommand) via connect_db.
--
-- Caller DEFINEs before running:
--   DEFINE TARGET_USER = <username>     (validated by the wrapper)
--   DEFINE STRATEGY    = REEXPIRE | EXTEND
--
-- "Expired account handling": an account whose password lifetime has lapsed. We do
--   NOT set a plaintext password (wallet rule). Two reversible remediation strategies:
--     * REEXPIRE : leave it EXPIRED and force a fresh password set at next login
--                  (re-issues PASSWORD EXPIRE so the grace clock is well-defined).
--                  Use for password-authenticated humans who must self-service reset.
--     * EXTEND   : clear the expiry by re-pointing the account at a profile with the
--                  appropriate PASSWORD_LIFE_TIME (no password typed). The wrapper
--                  passes the chosen profile via DEFINE NEW_PROFILE; if NEW_PROFILE is
--                  empty this strategy is a NOOP (nothing safe to do without a profile).
--
--   DEFINE NEW_PROFILE = <profile or empty>   (only used by EXTEND)
--
-- Idempotent: REEXPIRE on an already-EXPIRED (non-grace) account is a NOOP; EXTEND
--   when the account already uses NEW_PROFILE and is OPEN is a NOOP.
--
-- Versions: stable on 19c & 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_user     VARCHAR2(128) := UPPER('&TARGET_USER');
  v_strategy VARCHAR2(16)  := UPPER('&STRATEGY');
  v_profile  VARCHAR2(128) := UPPER('&NEW_PROFILE');
  v_status   VARCHAR2(64);
  v_curprof  VARCHAR2(128);
  v_maint    VARCHAR2(1);
  v_cnt      INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_users WHERE username = v_user;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20030, 'user '||v_user||' does not exist');
  END IF;
  SELECT account_status, profile, NVL(oracle_maintained,'N')
    INTO v_status, v_curprof, v_maint
    FROM dba_users WHERE username = v_user;

  IF v_user IN ('SYS','SYSTEM','SYSAUX','DBSNMP','XS$NULL') OR v_maint = 'Y' THEN
    RAISE_APPLICATION_ERROR(-20031, 'refusing to remediate Oracle-maintained account '||v_user);
  END IF;

  IF v_strategy = 'EXTEND' THEN
    IF v_profile IS NULL OR v_profile = '' THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: EXTEND requires NEW_PROFILE; nothing safe to do.');
      RETURN;
    END IF;
    IF v_curprof = v_profile AND v_status = 'OPEN' THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' already on profile '||v_profile||' and OPEN.');
    ELSE
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" PROFILE "'||v_profile||'"';
      -- unlock if it was locked by the expiry/grace path; clears EXPIRED on next auth
      IF v_status LIKE '%LOCKED%' THEN
        EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" ACCOUNT UNLOCK';
      END IF;
      DBMS_OUTPUT.PUT_LINE('OK: '||v_user||' moved to profile '||v_profile||' (expiry governed by that profile).');
    END IF;
  ELSE
    -- REEXPIRE (default)
    IF v_status = 'EXPIRED' THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' already EXPIRED (awaiting user password set).');
    ELSE
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" PASSWORD EXPIRE';
      DBMS_OUTPUT.PUT_LINE('OK: '||v_user||' re-expired; user must set a new password at next login.');
    END IF;
  END IF;
END;
/

COLUMN username       FORMAT A30
COLUMN account_status FORMAT A24
COLUMN profile        FORMAT A20
COLUMN expiry_date    FORMAT A20
SELECT username, account_status, profile,
       TO_CHAR(expiry_date,'YYYY-MM-DD HH24:MI') expiry_date
FROM   dba_users WHERE username = UPPER('&TARGET_USER');
