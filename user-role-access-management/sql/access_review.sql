-- access_review.sql
-- TIER: T1 | OBSERVE | periodic access review / recertification report (read-only)
-- Run via: connect_db urac access-review "@sql/access_review.sql"  (dba_ai_conn)
--
-- Produces the evidence pack a reviewer signs off during quarterly recertification:
--   * all accounts + status/lock/expiry/profile/last-login
--   * dormant / never-logged-in accounts
--   * privileged role membership (DBA, etc.)
--   * powerful ANY system privileges
--   * direct object grants WITH GRANT OPTION
--   * proxy-connect relationships
--   * default-password accounts (where the dictionary exposes it)
-- No DML/DDL. Idempotent by nature. Stable across Oracle 19c and 23ai.
-- (DBA_USERS.LAST_LOGIN exists on 12c+; on Data Guard run against the primary.)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 500
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

-- Configurable dormancy threshold (days). CONTRACT: the caller MUST define it before
-- running this file, so the symbol is always set and nothing prompts in -S mode:
--   * the wrapper (access_review.sh/.ps1) ALWAYS passes "DEFINE DORMANT_DAYS=<n>"
--     (its --dormant-days; default 90) before "@access_review.sql";
--   * a bare SQLcl MCP run should prefix it, e.g.:   DEFINE DORMANT_DAYS = 90
-- This file deliberately does NOT hardcode its own DEFINE so the caller's value always
-- wins (an in-file DEFINE would run after the caller's and override it).
SET DEFINE ON

COLUMN username        FORMAT A30
COLUMN account_status  FORMAT A22
COLUMN profile         FORMAT A24
COLUMN last_login      FORMAT A20
COLUMN created         FORMAT A20

PROMPT === 1. All accounts: status, profile, lifecycle (DBA_USERS) ===
SELECT username,
       account_status,
       profile,
       TO_CHAR(created,    'YYYY-MM-DD')           AS created,
       TO_CHAR(expiry_date,'YYYY-MM-DD')           AS expiry,
       TO_CHAR(lock_date,  'YYYY-MM-DD')           AS lock_date,
       TO_CHAR(last_login, 'YYYY-MM-DD HH24:MI')   AS last_login
FROM   dba_users
ORDER  BY account_status, username;

PROMPT
PROMPT === 2. Dormant / never-logged-in OPEN accounts (> &DORMANT_DAYS days or NULL) ===
SELECT username, account_status, profile,
       TO_CHAR(last_login,'YYYY-MM-DD HH24:MI') AS last_login,
       ROUND(SYSDATE - last_login)              AS idle_days
FROM   dba_users
WHERE  account_status = 'OPEN'
  AND  username NOT IN ('SYS','SYSTEM','XS$NULL')
  AND  oracle_maintained = 'N'
  AND  (last_login IS NULL OR last_login < SYSDATE - &DORMANT_DAYS)
ORDER  BY last_login NULLS FIRST;

PROMPT
PROMPT === 3. Privileged ROLE membership (recertify these first) ===
COLUMN granted_role FORMAT A30
SELECT grantee, granted_role, admin_option, default_role
FROM   dba_role_privs
WHERE  granted_role IN ('DBA','PDB_DBA','AUDIT_ADMIN','AUDIT_VIEWER','DV_OWNER','DV_ADMIN',
                        'CDB_DBA','IMP_FULL_DATABASE','EXP_FULL_DATABASE',
                        'DATAPUMP_EXP_FULL_DATABASE','DATAPUMP_IMP_FULL_DATABASE')
ORDER  BY granted_role, grantee;

PROMPT
PROMPT === 4. Powerful ANY/admin system privileges granted directly ===
COLUMN privilege FORMAT A35
SELECT grantee, privilege, admin_option
FROM   dba_sys_privs
WHERE  privilege LIKE '%ANY%'
   OR  privilege IN ('ALTER SYSTEM','ALTER DATABASE','BECOME USER','CREATE USER',
                     'ALTER USER','DROP USER','GRANT ANY PRIVILEGE','GRANT ANY ROLE',
                     'UNLIMITED TABLESPACE','SYSDBA','SYSOPER')
ORDER  BY grantee, privilege;

PROMPT
PROMPT === 5. Object grants WITH GRANT OPTION (delegated re-granting) ===
COLUMN owner FORMAT A22
COLUMN table_name FORMAT A30
SELECT grantee, owner, table_name, privilege
FROM   dba_tab_privs
WHERE  grantable = 'YES'
ORDER  BY grantee, owner, table_name;

PROMPT
PROMPT === 6. Proxy connect relationships (PROXY_USERS) ===
COLUMN proxy FORMAT A24
COLUMN client FORMAT A24
SELECT proxy, client, flags, authentication
FROM   proxy_users
ORDER  BY proxy, client;

PROMPT
PROMPT === 7. Accounts still on a DEFAULT/known password (DBA_USERS_WITH_DEFPWD) ===
-- View exists on 11g+; harmless if empty. Critical recertification finding.
SELECT username FROM dba_users_with_defpwd ORDER BY username;

PROMPT
PROMPT === Machine-parseable recertification metrics ===
SET HEADING OFF
SELECT 'KEYVAL open_accounts='||TO_CHAR(COUNT(*)) FROM dba_users WHERE account_status='OPEN';
SELECT 'KEYVAL dormant_accounts='||TO_CHAR(COUNT(*))
FROM   dba_users
WHERE  account_status='OPEN' AND oracle_maintained='N'
  AND  username NOT IN ('SYS','SYSTEM','XS$NULL')
  AND  (last_login IS NULL OR last_login < SYSDATE - &DORMANT_DAYS);
SELECT 'KEYVAL dba_role_members='||TO_CHAR(COUNT(*)) FROM dba_role_privs WHERE granted_role='DBA';
SELECT 'KEYVAL any_priv_grants='||TO_CHAR(COUNT(*)) FROM dba_sys_privs WHERE privilege LIKE '%ANY%';
SELECT 'KEYVAL grantable_obj_privs='||TO_CHAR(COUNT(*)) FROM dba_tab_privs WHERE grantable='YES';
SELECT 'KEYVAL proxy_relationships='||TO_CHAR(COUNT(*)) FROM proxy_users;
SELECT 'KEYVAL default_pwd_accounts='||TO_CHAR(COUNT(*)) FROM dba_users_with_defpwd;
SET HEADING ON

PROMPT === access_review.sql complete ===
