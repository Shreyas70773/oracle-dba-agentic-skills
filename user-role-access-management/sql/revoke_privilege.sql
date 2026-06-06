-- revoke_privilege.sql
-- TIER: T2 | REVERSIBLE | idempotent REVOKE of a system or object privilege / role
-- Run via: connect_db urac priv-revoke "DEFINE ...
--          @sql/revoke_privilege.sql"  (through SQLcl saved connection dba_ai_conn)
--
-- This is the REVERSE of grant_privilege.sql; together they make privilege grants a
-- reversible (T2) operation. Re-grant with grant_privilege.sql to undo a revoke.
--
-- Caller DEFINEs before running (same shape as grant_privilege.sql):
--   DEFINE GRANT_KIND  = SYS | OBJ | ROLE
--   DEFINE PRIV_NAME   = <privilege or role name>
--   DEFINE OBJ_NAME    = <owner.object>   (only for GRANT_KIND=OBJ; else _NONE_)
--   DEFINE GRANTEE     = <user or role to revoke from>
--
-- Behaviour:
--   * If the grantee does NOT currently hold the privilege/role -> no-op (NOOP, exit 0).
--   * Otherwise issues the appropriate REVOKE.
--
-- No SYS/SYSTEM. No plaintext creds. Stable across Oracle 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  k         VARCHAR2(8)   := UPPER('&GRANT_KIND');
  priv      VARCHAR2(128) := UPPER(TRIM('&PRIV_NAME'));
  obj       VARCHAR2(257) := '&OBJ_NAME';
  v_grantee VARCHAR2(128) := UPPER(TRIM('&GRANTEE'));
  v_cnt     INTEGER;
  v_ddl     VARCHAR2(600);
BEGIN
  IF NOT REGEXP_LIKE(v_grantee, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20001, 'invalid GRANTEE: '||v_grantee);
  END IF;

  IF k = 'SYS' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_sys_privs
     WHERE grantee = v_grantee AND privilege = priv;
    IF v_cnt = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' does not hold SYS priv '||priv||'.');
    ELSE
      v_ddl := 'REVOKE '||priv||' FROM "'||v_grantee||'"';
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: revoked SYS priv '||priv||' from '||v_grantee||'.');
    END IF;

  ELSIF k = 'ROLE' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_role_privs
     WHERE grantee = v_grantee AND granted_role = priv;
    IF v_cnt = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' does not hold role '||priv||'.');
    ELSE
      v_ddl := 'REVOKE '||priv||' FROM "'||v_grantee||'"';
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: revoked role '||priv||' from '||v_grantee||'.');
    END IF;

  ELSIF k = 'OBJ' THEN
    IF obj IS NULL OR obj = '_NONE_' OR INSTR(obj, '.') = 0 THEN
      RAISE_APPLICATION_ERROR(-20002, 'OBJ_NAME owner.object required for object revoke');
    END IF;
    DECLARE
      v_owner VARCHAR2(128) := UPPER(TRIM(SUBSTR(obj, 1, INSTR(obj,'.')-1)));
      v_objn  VARCHAR2(128) := UPPER(TRIM(SUBSTR(obj, INSTR(obj,'.')+1)));
    BEGIN
      IF NOT REGEXP_LIKE(v_owner, '^[A-Z][A-Z0-9_$#]{0,127}$')
         OR NOT REGEXP_LIKE(v_objn, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
        RAISE_APPLICATION_ERROR(-20003, 'invalid OBJ_NAME: '||obj);
      END IF;
      SELECT COUNT(*) INTO v_cnt FROM dba_tab_privs
       WHERE grantee = v_grantee AND owner = v_owner
         AND table_name = v_objn AND privilege = priv;
      IF v_cnt = 0 THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' does not hold '||priv||' on '||
                             v_owner||'.'||v_objn||'.');
      ELSE
        v_ddl := 'REVOKE '||priv||' ON "'||v_owner||'"."'||v_objn||'" FROM "'||v_grantee||'"';
        EXECUTE IMMEDIATE v_ddl;
        DBMS_OUTPUT.PUT_LINE('OK: revoked '||priv||' on '||v_owner||'.'||v_objn||
                             ' from '||v_grantee||'.');
      END IF;
    END;
  ELSE
    RAISE_APPLICATION_ERROR(-20004, 'GRANT_KIND must be SYS, OBJ or ROLE (got '||k||')');
  END IF;
END;
/

PROMPT === remaining grants for &GRANTEE (expect none for the revoked item) ===
SET HEADING OFF
SELECT 'KEYVAL sys_priv='||privilege
FROM   dba_sys_privs   WHERE grantee = UPPER('&GRANTEE') AND privilege = UPPER('&PRIV_NAME')
UNION ALL
SELECT 'KEYVAL role='||granted_role
FROM   dba_role_privs  WHERE grantee = UPPER('&GRANTEE') AND granted_role = UPPER('&PRIV_NAME')
UNION ALL
SELECT 'KEYVAL obj_priv='||privilege||' on='||owner||'.'||table_name
FROM   dba_tab_privs   WHERE grantee = UPPER('&GRANTEE') AND privilege = UPPER('&PRIV_NAME');
SET HEADING ON

PROMPT === revoke_privilege.sql complete ===
