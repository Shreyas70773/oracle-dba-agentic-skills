-- TIER: T2 | REVERSIBLE | lock or unlock a database account (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/lock_unlock_account.sh / .ps1 via connect_db (DEFINE + @this).
--
-- Caller DEFINEs before running:
--   DEFINE TARGET_USER = <username>          (validated by the wrapper)
--   DEFINE ACTION      = LOCK | UNLOCK
--
-- Behaviour:
--   * LOCK   : ALTER USER ... ACCOUNT LOCK    (reversible: UNLOCK restores access)
--   * UNLOCK : ALTER USER ... ACCOUNT UNLOCK
--   * Idempotent: if the account is already in the target state -> NOOP, exit 0.
--   * Guard: refuses to act on Oracle-maintained / system accounts (SYS, SYSTEM,
--     and ORACLE_MAINTAINED='Y') to avoid locking out the platform.
--
-- Versions: ACCOUNT LOCK/UNLOCK stable across 19c & 23ai. ORACLE_MAINTAINED column
--   exists in 12c+ (so both targets). Account states of interest:
--     OPEN, LOCKED, EXPIRED, EXPIRED & LOCKED, LOCKED(TIMED), EXPIRED & LOCKED(TIMED).

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_user      VARCHAR2(128) := UPPER('&TARGET_USER');
  v_action    VARCHAR2(16)  := UPPER('&ACTION');
  v_status    VARCHAR2(64);
  v_maint     VARCHAR2(1);
  v_cnt       INTEGER;
  v_is_locked BOOLEAN;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_users WHERE username = v_user;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20020, 'user '||v_user||' does not exist');
  END IF;

  SELECT account_status, NVL(oracle_maintained,'N')
    INTO v_status, v_maint
    FROM dba_users WHERE username = v_user;

  IF v_user IN ('SYS','SYSTEM','SYSAUX','DBSNMP','XS$NULL') OR v_maint = 'Y' THEN
    RAISE_APPLICATION_ERROR(-20021,
      'refusing to '||v_action||' Oracle-maintained/system account '||v_user);
  END IF;

  v_is_locked := (v_status LIKE '%LOCKED%');

  IF v_action = 'LOCK' THEN
    IF v_is_locked THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' already locked ('||v_status||').');
    ELSE
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" ACCOUNT LOCK';
      DBMS_OUTPUT.PUT_LINE('OK: locked '||v_user||'.');
    END IF;
  ELSIF v_action = 'UNLOCK' THEN
    IF NOT v_is_locked THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_user||' already unlocked ('||v_status||').');
    ELSE
      EXECUTE IMMEDIATE 'ALTER USER "'||v_user||'" ACCOUNT UNLOCK';
      DBMS_OUTPUT.PUT_LINE('OK: unlocked '||v_user||'.');
    END IF;
  ELSE
    RAISE_APPLICATION_ERROR(-20022, 'ACTION must be LOCK or UNLOCK (got '||v_action||')');
  END IF;
END;
/

COLUMN username       FORMAT A30
COLUMN account_status FORMAT A24
SELECT username, account_status FROM dba_users WHERE username = UPPER('&TARGET_USER');
