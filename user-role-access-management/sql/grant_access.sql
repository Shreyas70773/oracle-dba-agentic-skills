-- TIER: T2 | REVERSIBLE | fulfil a standard access request: grant/revoke a role or
--                          system privilege to a user (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/grant_access.sh / .ps1 via connect_db (DEFINE + @this).
--
-- Caller DEFINEs before running:
--   DEFINE GRANTEE    = <user or role>            (validated by the wrapper)
--   DEFINE PRIV_TYPE  = ROLE | SYSPRIV            (kind of access being granted)
--   DEFINE PRIV_NAME  = <role name or system privilege>   (validated by the wrapper)
--   DEFINE OPERATION  = GRANT | REVOKE            (revoke = the reverse / de-provision)
--   DEFINE WITH_ADMIN = Y | N                     (WITH ADMIN OPTION; default N)
--
-- "Standard access request fulfillment" = applying a PRE-APPROVED, catalogued access
--   bundle (a role) or a specific low-risk system privilege to a requester. Anything
--   that confers DBA-class power (DBA, ALL PRIVILEGES, GRANT ANY *, SYSDBA/SYSOPER,
--   BECOME USER, ALTER SYSTEM/DATABASE) is REFUSED here and routed to the T3 runbook.
--
-- Reversibility: every GRANT here has an exact inverse REVOKE (OPERATION=REVOKE),
--   which is how the wrapper's rollback note works.
--
-- Idempotent:
--   * GRANT  when the grant already exists -> NOOP.
--   * REVOKE when the grant is already absent -> NOOP.
--
-- Versions: GRANT/REVOKE of roles & system privileges stable across 19c & 23ai.
--   (23ai schema-level privileges / read-only users are out of scope for the standard
--   bundle; request those via a runbook.)

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_grantee   VARCHAR2(128) := UPPER('&GRANTEE');
  v_ptype     VARCHAR2(16)  := UPPER('&PRIV_TYPE');
  v_pname     VARCHAR2(256) := UPPER('&PRIV_NAME');
  v_op        VARCHAR2(16)  := UPPER('&OPERATION');
  v_admin     VARCHAR2(1)   := UPPER('&WITH_ADMIN');
  v_cnt       INTEGER;
  v_exists    BOOLEAN;
  v_ddl       VARCHAR2(4000);

  -- High-risk grants that must NOT go through the standard self-service path.
  TYPE t_blocklist IS TABLE OF VARCHAR2(64);
  v_block t_blocklist := t_blocklist(
    'DBA','PDB_DBA','CDB_DBA','ALL PRIVILEGES',
    'SYSDBA','SYSOPER','SYSBACKUP','SYSDG','SYSKM','SYSRAC',
    'BECOME USER','GRANT ANY PRIVILEGE','GRANT ANY ROLE','GRANT ANY OBJECT PRIVILEGE',
    'ALTER SYSTEM','ALTER DATABASE','DROP ANY TABLE','DELETE ANY TABLE','EXEMPT ACCESS POLICY',
    'CREATE ANY PROCEDURE','ALTER USER','CREATE USER','DROP USER','AUDIT SYSTEM');
BEGIN
  -- guard: grantee must exist as a user or a role
  SELECT COUNT(*) INTO v_cnt FROM (
    SELECT username AS nm FROM dba_users
    UNION ALL
    SELECT role AS nm FROM dba_roles
  ) WHERE nm = v_grantee;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20040, 'grantee '||v_grantee||' is neither an existing user nor role');
  END IF;

  -- guard: refuse high-risk privileges/roles on the self-service path. Exact-match
  -- blocklist plus catch-all 'GRANT ANY %' / '% ANY %' patterns so no broad ANY-class
  -- system privilege (SELECT/DROP/ALTER/EXECUTE ANY ...) can be smuggled into a bundle.
  IF v_pname MEMBER OF v_block
     OR v_pname LIKE 'GRANT ANY%'
     OR v_pname LIKE '% ANY %'
     OR v_pname LIKE '% ANY' THEN
    RAISE_APPLICATION_ERROR(-20041,
      v_pname||' is high-risk and is NOT a standard access bundle; use references/runbooks.md#privileged-grant');
  END IF;

  IF v_ptype = 'ROLE' THEN
    -- the role being granted must actually exist
    SELECT COUNT(*) INTO v_cnt FROM dba_roles WHERE role = v_pname;
    IF v_cnt = 0 THEN
      RAISE_APPLICATION_ERROR(-20042, 'role '||v_pname||' does not exist');
    END IF;
    SELECT COUNT(*) INTO v_cnt FROM dba_role_privs
     WHERE grantee = v_grantee AND granted_role = v_pname;
    v_exists := (v_cnt > 0);
  ELSIF v_ptype = 'SYSPRIV' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_sys_privs
     WHERE grantee = v_grantee AND privilege = v_pname;
    v_exists := (v_cnt > 0);
  ELSE
    RAISE_APPLICATION_ERROR(-20043, 'PRIV_TYPE must be ROLE or SYSPRIV (got '||v_ptype||')');
  END IF;

  IF v_op = 'GRANT' THEN
    IF v_exists THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' already has '||v_ptype||' '||v_pname||'.');
    ELSE
      v_ddl := 'GRANT '||v_pname||' TO "'||v_grantee||'"';
      IF v_admin = 'Y' THEN v_ddl := v_ddl||' WITH ADMIN OPTION'; END IF;
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: granted '||v_ptype||' '||v_pname||' to '||v_grantee||'.');
    END IF;
  ELSIF v_op = 'REVOKE' THEN
    IF NOT v_exists THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' does not currently have '||v_ptype||' '||v_pname||'.');
    ELSE
      EXECUTE IMMEDIATE 'REVOKE '||v_pname||' FROM "'||v_grantee||'"';
      DBMS_OUTPUT.PUT_LINE('OK: revoked '||v_ptype||' '||v_pname||' from '||v_grantee||'.');
    END IF;
  ELSE
    RAISE_APPLICATION_ERROR(-20044, 'OPERATION must be GRANT or REVOKE (got '||v_op||')');
  END IF;
END;
/

-- Echo the grantee's current roles + system privileges for the operator / postcheck.
COLUMN grantee      FORMAT A30
COLUMN granted      FORMAT A40
COLUMN kind         FORMAT A8
COLUMN adm          FORMAT A3
SELECT grantee, granted_role AS granted, 'ROLE' AS kind, admin_option AS adm
FROM   dba_role_privs WHERE grantee = UPPER('&GRANTEE')
UNION ALL
SELECT grantee, privilege AS granted, 'SYSPRIV' AS kind, admin_option AS adm
FROM   dba_sys_privs  WHERE grantee = UPPER('&GRANTEE')
ORDER  BY kind, granted;
