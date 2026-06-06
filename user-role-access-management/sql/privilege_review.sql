-- privilege_review.sql
-- TIER: T1 | OBSERVE | read-only system/object/role privilege inventory for a grantee
-- Run via: connect_db urac priv-review "DEFINE GRANTEE=<name>
--          @sql/privilege_review.sql"  (SQLcl saved connection dba_ai_conn)
--
-- Caller may DEFINE:
--   DEFINE GRANTEE = <user or role>   (default: report all grantees if left _ALL_)
--
-- No DML/DDL. Used both as a standalone privilege report and as the dry-run preview
-- for grant_privilege.sh (so an operator sees current state before granting/revoking).
-- Stable across Oracle 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

-- CONTRACT: caller defines GRANTEE before running this file. The wrapper
-- (grant_privilege.sh/.ps1 'review') ALWAYS passes "DEFINE GRANTEE=<name|_ALL_>" so the
-- symbol is set and nothing prompts. Bare MCP run: prefix DEFINE GRANTEE = "_ALL_".
-- No in-file hardcode, so the caller's value always wins.
SET DEFINE ON

COLUMN grantee   FORMAT A30
COLUMN privilege FORMAT A35
COLUMN owner     FORMAT A30
COLUMN object    FORMAT A30
COLUMN admin     FORMAT A6
COLUMN grantable FORMAT A6

PROMPT === System privileges (DBA_SYS_PRIVS) ===
SELECT grantee, privilege, admin_option AS admin, common
FROM   dba_sys_privs
WHERE  ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'))
ORDER  BY grantee, privilege;

PROMPT
PROMPT === Role grants (DBA_ROLE_PRIVS) ===
SELECT grantee, granted_role AS privilege, admin_option AS admin, default_role
FROM   dba_role_privs
WHERE  ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'))
ORDER  BY grantee, granted_role;

PROMPT
PROMPT === Object privileges (DBA_TAB_PRIVS) ===
SELECT grantee, privilege, owner, table_name AS object, grantable
FROM   dba_tab_privs
WHERE  ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'))
ORDER  BY grantee, owner, table_name, privilege;

PROMPT
PROMPT === Sensitive / high-blast-radius grants to watch (review focus) ===
COLUMN finding FORMAT A60
SELECT grantee, granted_role AS finding, 'role' AS kind
FROM   dba_role_privs
WHERE  granted_role IN ('DBA','SYSDBA','SYSOPER','PDB_DBA','AUDIT_ADMIN','DV_OWNER','DATAPUMP_EXP_FULL_DATABASE','DATAPUMP_IMP_FULL_DATABASE')
  AND  ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'))
UNION ALL
SELECT grantee, privilege AS finding, 'sysprv' AS kind
FROM   dba_sys_privs
WHERE  privilege IN ('SELECT ANY TABLE','ALTER ANY TABLE','DROP ANY TABLE','GRANT ANY PRIVILEGE',
                     'GRANT ANY ROLE','GRANT ANY OBJECT PRIVILEGE','CREATE ANY PROCEDURE',
                     'EXECUTE ANY PROCEDURE','ALTER SYSTEM','BECOME USER','CREATE USER',
                     'ALTER USER','DROP USER')
  AND  ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'))
ORDER  BY 1, 3, 2;

PROMPT
PROMPT === Machine-parseable counts ===
SET HEADING OFF
SELECT 'KEYVAL sys_priv_count='||TO_CHAR(COUNT(*)) FROM dba_sys_privs
 WHERE ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'));
SELECT 'KEYVAL role_grant_count='||TO_CHAR(COUNT(*)) FROM dba_role_privs
 WHERE ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'));
SELECT 'KEYVAL obj_priv_count='||TO_CHAR(COUNT(*)) FROM dba_tab_privs
 WHERE ('&GRANTEE' = '_ALL_' OR grantee = UPPER('&GRANTEE'));
SET HEADING ON

PROMPT === privilege_review.sql complete ===
