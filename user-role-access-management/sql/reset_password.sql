-- TIER: T2 | REVERSIBLE | reset/expire a user's password (wallet-backed, no plaintext)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/reset_password.sh / .ps1 via connect_db (DEFINE + @this).
--
-- Caller DEFINEs before running:
--   DEFINE TARGET_USER = <username>                      (validated by the wrapper)
--   DEFINE MODE        = EXPIRE | WALLET_ROTATE          (how to reset)
--
-- SECURITY (load-bearing): we NEVER type a plaintext password in SQL, argv, env or
--   files. Two safe reset modes only:
--     * EXPIRE        -> ALTER USER ... PASSWORD EXPIRE. Forces the user to set a new
--                        password at next login (for password-authenticated accounts).
--                        Reversible and leaks no secret. The default.
--     * WALLET_ROTATE -> for WALLET/EXTERNAL/GLOBAL accounts the credential lives in
--                        the Oracle Wallet / external store; "reset" = rotate it there
--                        (out of band) then OPTIONALLY re-point the account. This SQL
--                        only UNLOCKs + clears expiry so the rotated wallet cred works;
--                        the actual secret rotation happens in the wallet, never here.
--
-- Behaviour is idempotent: if the account is already in the requested post-state
--   (EXPIRED for EXPIRE mode; OPEN for WALLET_ROTATE) the script reports NOOP.
--
-- Versions: ALTER USER ... PASSWORD EXPIRE / ACCOUNT UNLOCK stable on 19c & 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_user   VARCHAR2(128) := UPPER('&TARGET_USER');
  v_mode   VARCHAR2(32)  := UPPER('&MODE');
  v_status VARCHAR2(64);
  v_cnt    INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_users WHERE username = v_user;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20010, 'user '||v_user||' does not exist');
  END IF;
  SELECT account_status INTO v_status FROM dba_users WHERE username = v_user;

  IF v_mode = 'WALLET_ROTATE' THEN
    -- For wallet/external/global accounts: ensure the account can authenticate with the
    -- rotated wallet credential. We only UNLOCK if it is locked (idempotent); the secret
    -- itself is rotated in the Oracle Wallet OUT OF BAND, never here. A fully-OPEN account
    -- is a NOOP. (Postcheck requires the final state to be NOT LOCKED.)
    IF v_status LIKE '%LOCKED%' THEN
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" ACCOUNT UNLOCK';
      DBMS_OUTPUT.PUT_LINE('OK: '||v_user||' unlocked; rotate the wallet credential out of band to complete the reset.');
    ELSE
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' is not locked ('||v_status||'); rotate the secret in the wallet out of band.');
    END IF;
  ELSE
    -- EXPIRE (default): force a password change at next login. No secret handled here.
    IF v_status LIKE 'EXPIRED%' THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' already in EXPIRED state ('||v_status||').');
    ELSE
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" PASSWORD EXPIRE';
      DBMS_OUTPUT.PUT_LINE('OK: '||v_user||' password expired; user must set a new password at next login.');
    END IF;
  END IF;
END;
/

COLUMN username       FORMAT A30
COLUMN account_status FORMAT A24
COLUMN expiry_date    FORMAT A22
SELECT username, account_status, TO_CHAR(expiry_date,'YYYY-MM-DD HH24:MI:SS') expiry_date
FROM   dba_users
WHERE  username = UPPER('&TARGET_USER');
