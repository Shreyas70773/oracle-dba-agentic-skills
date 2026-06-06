-- grant_privilege.sql
-- TIER: T2 | REVERSIBLE | idempotent GRANT of a system or object privilege / role
-- Run via: connect_db urac priv-grant "DEFINE ...
--          @sql/grant_privilege.sql"  (through SQLcl saved connection dba_ai_conn)
--
-- Caller DEFINEs before running:
--   DEFINE GRANT_KIND  = SYS | OBJ | ROLE   (privilege class)
--   DEFINE PRIV_NAME   = <privilege or role name>   e.g. CREATE SESSION / SELECT / DBA
--   DEFINE OBJ_NAME    = <owner.object>             (only for GRANT_KIND=OBJ; else _NONE_)
--   DEFINE GRANTEE     = <user or role to receive it>
--   DEFINE ADMIN_OPT   = Y | N    (WITH ADMIN OPTION for SYS/ROLE; ignored otherwise)
--   DEFINE GRANT_OPT   = Y | N    (WITH GRANT OPTION for OBJ; ignored otherwise)
--
-- Behaviour:
--   * If the grantee ALREADY holds the privilege/role (with at least the requested
--     admin/grant option) -> no-op (prints NOOP, exit 0).
--   * Otherwise issues the appropriate GRANT.
-- Reverse: revoke_privilege.sql (REVOKE) — this is why the wrapper rates it T2.
--
-- Least privilege: dba_ai_conn must itself hold the privilege WITH ADMIN OPTION (or
-- be a grantor of the object) to delegate it. No SYS/SYSTEM. No plaintext creds.
-- Stable across Oracle 19c and 23ai.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET VERIFY OFF
WHENEVER SQLERROR EXIT 1

DECLARE
  k         VARCHAR2(8)   := UPPER('&GRANT_KIND');
  priv      VARCHAR2(128) := UPPER(TRIM('&PRIV_NAME'));
  obj       VARCHAR2(257) := '&OBJ_NAME';
  v_grantee VARCHAR2(128) := UPPER(TRIM('&GRANTEE'));
  admin_y   BOOLEAN       := UPPER('&ADMIN_OPT') = 'Y';
  grant_y   BOOLEAN       := UPPER('&GRANT_OPT') = 'Y';
  v_cnt     INTEGER;
  v_ddl     VARCHAR2(600);

  -- High-risk (DBA-class) grants the T2 self-service path MUST refuse. Granting any of
  -- these confers control-plane power; per the oracle-dba-common autonomy policy (max
  -- self-execute = T2) they are routed to the audited Tier-3 runbook (#privileged-grant),
  -- where a human supplies an approval token. Aligned with grant_access.sql /
  -- create_role.sql so every T2 grant path enforces the same blocklist. REVOKE (in
  -- revoke_privilege.sql) is deliberately NOT blocked: de-escalation is always safe.
  TYPE t_blocklist IS TABLE OF VARCHAR2(64);
  v_block t_blocklist := t_blocklist(
    'DBA','PDB_DBA','CDB_DBA','ALL PRIVILEGES',
    'SYSDBA','SYSOPER','SYSBACKUP','SYSDG','SYSKM','SYSRAC',
    'BECOME USER','GRANT ANY PRIVILEGE','GRANT ANY ROLE','GRANT ANY OBJECT PRIVILEGE',
    'ALTER SYSTEM','ALTER DATABASE','CREATE USER','ALTER USER','DROP USER',
    'AUDIT SYSTEM','EXEMPT ACCESS POLICY');
BEGIN
  -- Validate identifier-ish inputs (defence-in-depth against injection via DEFINE).
  IF NOT REGEXP_LIKE(v_grantee, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20001, 'invalid GRANTEE: '||v_grantee);
  END IF;

  -- Refuse DBA-class system privileges / roles on the self-service GRANT path. The
  -- exact-match blocklist plus the catch-all 'GRANT ANY %' / '% ANY %' patterns stop a
  -- caller from smuggling control-plane power through this T2 wrapper.
  IF k IN ('SYS','ROLE')
     AND ( priv MEMBER OF v_block
           OR priv LIKE 'GRANT ANY%'
           OR priv LIKE '% ANY %'
           OR priv LIKE '% ANY' ) THEN
    RAISE_APPLICATION_ERROR(-20005,
      priv||' is a DBA-class / high-risk grant and is NOT permitted on the T2 self-service '||
      'path; use references/runbooks.md#privileged-grant (human approval token required).');
  END IF;

  IF k = 'SYS' THEN
    -- already granted (at >= requested admin option)?
    SELECT COUNT(*) INTO v_cnt
    FROM   dba_sys_privs
    WHERE  grantee = v_grantee
      AND  privilege = priv
      AND  (NOT admin_y OR admin_option = 'YES');
    IF v_cnt > 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' already has SYS priv '||priv||
                           CASE WHEN admin_y THEN ' WITH ADMIN OPTION' END||'.');
    ELSE
      v_ddl := 'GRANT '||priv||' TO "'||v_grantee||'"'||
               CASE WHEN admin_y THEN ' WITH ADMIN OPTION' END;
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: granted SYS priv '||priv||' to '||v_grantee||'.');
    END IF;

  ELSIF k = 'ROLE' THEN
    SELECT COUNT(*) INTO v_cnt
    FROM   dba_role_privs
    WHERE  grantee = v_grantee
      AND  granted_role = priv
      AND  (NOT admin_y OR admin_option = 'YES');
    IF v_cnt > 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' already has role '||priv||
                           CASE WHEN admin_y THEN ' WITH ADMIN OPTION' END||'.');
    ELSE
      v_ddl := 'GRANT '||priv||' TO "'||v_grantee||'"'||
               CASE WHEN admin_y THEN ' WITH ADMIN OPTION' END;
      EXECUTE IMMEDIATE v_ddl;
      DBMS_OUTPUT.PUT_LINE('OK: granted role '||priv||' to '||v_grantee||'.');
    END IF;

  ELSIF k = 'OBJ' THEN
    IF obj IS NULL OR obj = '_NONE_' OR INSTR(obj, '.') = 0 THEN
      RAISE_APPLICATION_ERROR(-20002, 'OBJ_NAME owner.object required for object grant');
    END IF;
    -- normalise owner.object
    DECLARE
      v_owner VARCHAR2(128) := UPPER(TRIM(SUBSTR(obj, 1, INSTR(obj,'.')-1)));
      v_objn  VARCHAR2(128) := UPPER(TRIM(SUBSTR(obj, INSTR(obj,'.')+1)));
    BEGIN
      IF NOT REGEXP_LIKE(v_owner, '^[A-Z][A-Z0-9_$#]{0,127}$')
         OR NOT REGEXP_LIKE(v_objn, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
        RAISE_APPLICATION_ERROR(-20003, 'invalid OBJ_NAME: '||obj);
      END IF;
      SELECT COUNT(*) INTO v_cnt
      FROM   dba_tab_privs
      WHERE  grantee = v_grantee
        AND  owner = v_owner
        AND  table_name = v_objn
        AND  privilege = priv
        AND  (NOT grant_y OR grantable = 'YES');
      IF v_cnt > 0 THEN
        DBMS_OUTPUT.PUT_LINE('NOOP: '||v_grantee||' already has '||priv||' on '||
                             v_owner||'.'||v_objn||
                             CASE WHEN grant_y THEN ' WITH GRANT OPTION' END||'.');
      ELSE
        v_ddl := 'GRANT '||priv||' ON "'||v_owner||'"."'||v_objn||'" TO "'||v_grantee||'"'||
                 CASE WHEN grant_y THEN ' WITH GRANT OPTION' END;
        EXECUTE IMMEDIATE v_ddl;
        DBMS_OUTPUT.PUT_LINE('OK: granted '||priv||' on '||v_owner||'.'||v_objn||
                             ' to '||v_grantee||'.');
      END IF;
    END;
  ELSE
    RAISE_APPLICATION_ERROR(-20004, 'GRANT_KIND must be SYS, OBJ or ROLE (got '||k||')');
  END IF;
END;
/

-- Echo resulting privilege state for the operator / postcheck (greppable).
PROMPT === resulting grants for &GRANTEE ===
SET HEADING OFF
SELECT 'KEYVAL sys_priv='||privilege||' admin='||admin_option
FROM   dba_sys_privs   WHERE grantee = UPPER('&GRANTEE') AND privilege = UPPER('&PRIV_NAME')
UNION ALL
SELECT 'KEYVAL role='||granted_role||' admin='||admin_option
FROM   dba_role_privs  WHERE grantee = UPPER('&GRANTEE') AND granted_role = UPPER('&PRIV_NAME')
UNION ALL
SELECT 'KEYVAL obj_priv='||privilege||' on='||owner||'.'||table_name||' grantable='||grantable
FROM   dba_tab_privs   WHERE grantee = UPPER('&GRANTEE') AND privilege = UPPER('&PRIV_NAME');
SET HEADING ON

PROMPT === grant_privilege.sql complete ===
