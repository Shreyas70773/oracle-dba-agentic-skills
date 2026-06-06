-- TIER: T2 | REVERSIBLE | create a role, load it with privileges, assign it (idempotent)
-- Mechanism: sqlcl-mcp -> run via SQLcl MCP run-sql on saved connection dba_ai_conn.
-- Also driven by scripts/create_role.sh / .ps1 via connect_db (DEFINE + @this).
--
-- Caller DEFINEs before running:
--   DEFINE ROLE_NAME  = <role to create>                  (validated by the wrapper)
--   DEFINE SYS_PRIVS  = <comma-list of system privileges or empty>
--   DEFINE ROLE_PRIVS = <comma-list of roles to nest into this role or empty>
--   DEFINE ASSIGN_TO  = <comma-list of users/roles to grant the role to or empty>
--
-- "Role creation & assignment": create the role if missing, GRANT the requested
--   member privileges/roles into it, then GRANT the role to the requested grantees.
--   All steps are reversible (DROP ROLE / REVOKE ... ; see the wrapper rollback note).
--
-- Idempotent:
--   * Role already exists -> skip CREATE (NOOP), still re-assert membership/grants.
--   * Re-granting an already-held privilege/role is a no-op in Oracle, so re-running
--     converges to the desired baseline without error.
--
-- Safety: the same high-risk blocklist as grant_access.sql applies to SYS_PRIVS so a
--   "standard" role cannot smuggle in DBA-class power; high-risk content -> runbook.
--
-- Versions: CREATE ROLE / GRANT stable across 19c & 23ai. (23ai schema-level privs are
--   out of scope here.)

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_role     VARCHAR2(128) := UPPER('&ROLE_NAME');
  v_sysprivs VARCHAR2(4000):= UPPER('&SYS_PRIVS');
  v_rolprivs VARCHAR2(4000):= UPPER('&ROLE_PRIVS');
  v_assign   VARCHAR2(4000):= UPPER('&ASSIGN_TO');
  v_cnt      INTEGER;

  TYPE t_list IS TABLE OF VARCHAR2(256);
  v_block t_list := t_list(
    'DBA','PDB_DBA','CDB_DBA','ALL PRIVILEGES',
    'SYSDBA','SYSOPER','SYSBACKUP','SYSDG','SYSKM','SYSRAC',
    'GRANT ANY PRIVILEGE','GRANT ANY ROLE','GRANT ANY OBJECT PRIVILEGE','BECOME USER',
    'ALTER SYSTEM','ALTER DATABASE','CREATE USER','DROP USER','ALTER USER','AUDIT SYSTEM',
    'EXEMPT ACCESS POLICY');

  -- split a comma list into trimmed, non-empty tokens
  FUNCTION split(p IN VARCHAR2) RETURN t_list IS
    v t_list := t_list();
    s VARCHAR2(4000) := p;
    tok VARCHAR2(256);
    pos PLS_INTEGER;
  BEGIN
    IF s IS NULL THEN RETURN v; END IF;
    LOOP
      pos := INSTR(s, ',');
      IF pos = 0 THEN tok := TRIM(s); s := NULL; ELSE tok := TRIM(SUBSTR(s,1,pos-1)); s := SUBSTR(s,pos+1); END IF;
      IF tok IS NOT NULL AND tok <> '' THEN v.EXTEND; v(v.COUNT) := tok; END IF;
      EXIT WHEN s IS NULL;
    END LOOP;
    RETURN v;
  END;

  PROCEDURE assert_not_blocked(p IN VARCHAR2) IS
  BEGIN
    -- Exact-match blocklist plus catch-all 'GRANT ANY %' / '% ANY %' patterns so no broad
    -- ANY-class system privilege (SELECT/DROP/ALTER/EXECUTE ANY ...) can be smuggled in.
    IF p MEMBER OF v_block
       OR p LIKE 'GRANT ANY%'
       OR p LIKE '% ANY %'
       OR p LIKE '% ANY' THEN
      RAISE_APPLICATION_ERROR(-20051,
        p||' is high-risk and must not be packaged into a standard role; use references/runbooks.md#privileged-grant');
    END IF;
  END;

  v_items t_list;
BEGIN
  -- 1) create role if missing
  SELECT COUNT(*) INTO v_cnt FROM dba_roles WHERE role = v_role;
  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: role '||v_role||' already exists; re-asserting its grants.');
  ELSE
    EXECUTE IMMEDIATE 'CREATE ROLE "'||v_role||'"';
    DBMS_OUTPUT.PUT_LINE('OK: created role '||v_role||'.');
  END IF;

  -- 2) load system privileges into the role (blocklist enforced)
  v_items := split(v_sysprivs);
  FOR i IN 1 .. v_items.COUNT LOOP
    assert_not_blocked(v_items(i));
    EXECUTE IMMEDIATE 'GRANT '||v_items(i)||' TO "'||v_role||'"';
    DBMS_OUTPUT.PUT_LINE('  + syspriv '||v_items(i)||' -> '||v_role);
  END LOOP;

  -- 3) nest other roles into this role
  v_items := split(v_rolprivs);
  FOR i IN 1 .. v_items.COUNT LOOP
    assert_not_blocked(v_items(i));
    SELECT COUNT(*) INTO v_cnt FROM dba_roles WHERE role = v_items(i);
    IF v_cnt = 0 THEN RAISE_APPLICATION_ERROR(-20052, 'nested role '||v_items(i)||' does not exist'); END IF;
    EXECUTE IMMEDIATE 'GRANT "'||v_items(i)||'" TO "'||v_role||'"';
    DBMS_OUTPUT.PUT_LINE('  + role '||v_items(i)||' -> '||v_role);
  END LOOP;

  -- 4) assign the role to users/roles
  v_items := split(v_assign);
  FOR i IN 1 .. v_items.COUNT LOOP
    SELECT COUNT(*) INTO v_cnt FROM (
      SELECT username nm FROM dba_users UNION ALL SELECT role nm FROM dba_roles
    ) WHERE nm = v_items(i);
    IF v_cnt = 0 THEN RAISE_APPLICATION_ERROR(-20053, 'grantee '||v_items(i)||' is neither user nor role'); END IF;
    EXECUTE IMMEDIATE 'GRANT "'||v_role||'" TO "'||v_items(i)||'"';
    DBMS_OUTPUT.PUT_LINE('  = role '||v_role||' -> '||v_items(i));
  END LOOP;
END;
/

PROMPT == role definition (system privileges held by the role) ==
COLUMN role FORMAT A30
COLUMN privilege FORMAT A30
SELECT '&ROLE_NAME' AS role, privilege FROM dba_sys_privs WHERE grantee = UPPER('&ROLE_NAME')
UNION ALL
SELECT '&ROLE_NAME' AS role, granted_role FROM dba_role_privs WHERE grantee = UPPER('&ROLE_NAME')
ORDER BY privilege;

PROMPT == role assignments (grantees of this role) ==
COLUMN grantee FORMAT A30
SELECT grantee FROM dba_role_privs WHERE granted_role = UPPER('&ROLE_NAME') ORDER BY grantee;
