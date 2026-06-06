-- TIER: T2 | REVERSIBLE | create an application schema (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/create_schema.sh / .ps1 via connect_db (DEFINE + @this).
--
-- A "schema" in Oracle is a user that owns objects. This creates that owner account
--   (wallet/externally identified -> NO plaintext password), gives it a tablespace,
--   quota and the minimal object-creation privileges (CREATE SESSION + CREATE TABLE/
--   VIEW/SEQUENCE/PROCEDURE/TRIGGER/TYPE), then locks it. Application connections use
--   the wallet-backed credential; the lock is lifted by the access-request flow when
--   the app is wired in.
--
-- Caller DEFINEs before running:
--   DEFINE SCHEMA_NAME = <schema/owner name>      (validated by the wrapper)
--   DEFINE DEF_TS      = <default tablespace>     (e.g. APPDATA)
--   DEFINE TEMP_TS     = <temp tablespace>        (e.g. TEMP)
--   DEFINE QUOTA       = <quota>                  (UNLIMITED or e.g. 2G)
--   DEFINE AUTHTYPE    = WALLET | EXTERNAL | GLOBAL
--   DEFINE EXTNAME     = <external/global name or empty>
--
-- Behaviour / idempotency:
--   * If the schema user already EXISTS -> NOOP for creation; privileges are still
--     re-asserted with GRANT (granting an already-held privilege is itself a no-op in
--     Oracle), so re-running converges the schema to the desired baseline safely.
--
-- Versions: portable across 19c & 23ai. (23ai also supports schema-only accounts via
--   NO AUTHENTICATION; we keep the portable EXTERNAL/wallet form for both targets.)

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_schema   VARCHAR2(128) := UPPER('&SCHEMA_NAME');
  v_def_ts   VARCHAR2(128) := UPPER('&DEF_TS');
  v_temp_ts  VARCHAR2(128) := UPPER('&TEMP_TS');
  v_quota    VARCHAR2(64)  := '&QUOTA';
  v_authtype VARCHAR2(16)  := UPPER('&AUTHTYPE');
  v_extname  VARCHAR2(1024):= '&EXTNAME';
  v_auth     VARCHAR2(2000);
  v_ddl      VARCHAR2(4000);
  v_cnt      INTEGER;

  TYPE t_priv IS TABLE OF VARCHAR2(64);
  v_privs t_priv := t_priv(
    'CREATE SESSION','CREATE TABLE','CREATE VIEW','CREATE SEQUENCE',
    'CREATE PROCEDURE','CREATE TRIGGER','CREATE TYPE','CREATE SYNONYM');
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_users WHERE username = v_schema;

  IF v_cnt = 0 THEN
    CASE v_authtype
      WHEN 'EXTERNAL' THEN
        v_auth := CASE WHEN v_extname IS NULL OR v_extname='' THEN 'IDENTIFIED EXTERNALLY'
                       ELSE 'IDENTIFIED EXTERNALLY AS '''||v_extname||'''' END;
      WHEN 'GLOBAL' THEN
        v_auth := 'IDENTIFIED GLOBALLY AS '''||v_extname||'''';
      ELSE
        v_auth := 'IDENTIFIED EXTERNALLY';
    END CASE;

    v_ddl := 'CREATE USER "'||v_schema||'" '||v_auth;
    IF v_def_ts  IS NOT NULL AND v_def_ts  <> '' THEN v_ddl := v_ddl||' DEFAULT TABLESPACE "'||v_def_ts||'"'; END IF;
    IF v_temp_ts IS NOT NULL AND v_temp_ts <> '' THEN v_ddl := v_ddl||' TEMPORARY TABLESPACE "'||v_temp_ts||'"'; END IF;
    IF v_quota IS NOT NULL AND v_quota <> '' THEN
      IF UPPER(v_quota) = 'UNLIMITED' THEN
        v_ddl := v_ddl||' QUOTA UNLIMITED ON "'||NVL(v_def_ts,'USERS')||'"';
      ELSE
        v_ddl := v_ddl||' QUOTA '||v_quota||' ON "'||NVL(v_def_ts,'USERS')||'"';
      END IF;
    END IF;
    v_ddl := v_ddl||' ACCOUNT LOCK';
    EXECUTE IMMEDIATE v_ddl;
    DBMS_OUTPUT.PUT_LINE('OK: created schema owner '||v_schema||' (account LOCK).');
  ELSE
    DBMS_OUTPUT.PUT_LINE('NOOP: schema owner '||v_schema||' already exists; re-asserting baseline privileges.');
  END IF;

  -- (Re)assert the minimal object-creation privilege baseline. Re-granting an already
  -- held privilege is a harmless no-op, so this converges idempotently.
  FOR i IN 1 .. v_privs.COUNT LOOP
    EXECUTE IMMEDIATE 'GRANT '||v_privs(i)||' TO "'||v_schema||'"';
  END LOOP;
  DBMS_OUTPUT.PUT_LINE('OK: object-creation privilege baseline ensured for '||v_schema||'.');
END;
/

COLUMN username           FORMAT A30
COLUMN account_status     FORMAT A18
COLUMN default_tablespace FORMAT A20
COLUMN profile            FORMAT A16
SELECT username, account_status, default_tablespace, profile
FROM   dba_users WHERE username = UPPER('&SCHEMA_NAME');

COLUMN privilege FORMAT A30
PROMPT == granted system privileges ==
SELECT privilege FROM dba_sys_privs WHERE grantee = UPPER('&SCHEMA_NAME') ORDER BY privilege;
