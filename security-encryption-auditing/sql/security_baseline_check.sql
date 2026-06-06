-- security_baseline_check.sql
-- TIER: T1 | OBSERVE | read-only security baseline / CIS-style hardening assessment
-- Run via SQLcl saved connection dba_ai_conn:  @security_baseline_check.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. ASSESS ONLY — never changes a setting. Each check emits a
-- KEYVAL pass/fail line keyed by a CIS-aligned control id so the wrapper can score it.
--
-- This is the assessment half of "Security baseline / CIS hardening" (L2). Applying a
-- fix is gated: parameter changes go through scripts/harden_baseline.{sh,ps1} (T2,
-- dry-run default); structural/Vault-style controls are runbook-only (T3).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Security-relevant initialization parameters — V$PARAMETER ===
COLUMN name  FORMAT A28
COLUMN value FORMAT A40
SELECT name, value
FROM   v$parameter
WHERE  name IN ('sec_case_sensitive_logon','sec_max_failed_login_attempts',
                'sec_protocol_error_further_action','remote_login_passwordfile',
                'remote_os_authent','os_authent_prefix','audit_trail',
                'audit_sys_operations','sql92_security','o7_dictionary_accessibility',
                'global_names','resource_limit')
ORDER  BY name;

PROMPT
PROMPT === Accounts with default / weak password (hash check) — DBA_USERS_WITH_DEFPWD ===
COLUMN username FORMAT A30
SELECT username FROM dba_users_with_defpwd ORDER BY username;

PROMPT
PROMPT === Open accounts using EXTERNAL / no real password verifier — DBA_USERS ===
COLUMN username        FORMAT A30
COLUMN authentication_type FORMAT A20
COLUMN account_status  FORMAT A22
SELECT username, authentication_type, account_status
FROM   dba_users
WHERE  account_status = 'OPEN'
  AND  authentication_type IN ('EXTERNAL','NONE')
ORDER  BY username;

PROMPT
PROMPT === PUBLIC grants on powerful packages (CIS) — DBA_TAB_PRIVS ===
COLUMN table_name FORMAT A24
COLUMN privilege  FORMAT A14
SELECT table_name, privilege
FROM   dba_tab_privs
WHERE  grantee = 'PUBLIC'
  AND  table_name IN ('UTL_FILE','UTL_TCP','UTL_HTTP','UTL_SMTP','DBMS_SQL',
                      'DBMS_SCHEDULER','DBMS_JOB','DBMS_LOB','DBMS_RANDOM')
ORDER  BY table_name, privilege;

PROMPT
PROMPT === Users with powerful system privileges (audit) — DBA_SYS_PRIVS ===
COLUMN grantee   FORMAT A28
COLUMN privilege FORMAT A30
SELECT grantee, privilege, admin_option
FROM   dba_sys_privs
WHERE  privilege IN ('SELECT ANY TABLE','ALTER SYSTEM','GRANT ANY PRIVILEGE',
                     'GRANT ANY ROLE','CREATE ANY PROCEDURE','BECOME USER',
                     'EXEMPT ACCESS POLICY','ALTER USER','DROP ANY TABLE')
  AND  grantee NOT IN ('SYS','SYSTEM','DBA','SYSBACKUP','SYSKM','SYSDG')
ORDER  BY privilege, grantee
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Profiles: password lifetime/lockout policy (CIS) — DBA_PROFILES ===
COLUMN profile        FORMAT A24
COLUMN resource_name  FORMAT A30
COLUMN limit          FORMAT A20
SELECT profile, resource_name, limit
FROM   dba_profiles
WHERE  resource_type = 'PASSWORD'
  AND  resource_name IN ('FAILED_LOGIN_ATTEMPTS','PASSWORD_LOCK_TIME',
                         'PASSWORD_LIFE_TIME','PASSWORD_REUSE_MAX',
                         'PASSWORD_REUSE_TIME','INACTIVE_ACCOUNT_TIME',
                         'PASSWORD_VERIFY_FUNCTION')
ORDER  BY profile, resource_name;

PROMPT
PROMPT === KEYVAL baseline scorecard (machine-parseable; control=PASS|FAIL) ===
SET HEADING OFF
-- CIS-aligned control checks. PASS/FAIL is computed in-DB so the wrapper just scores.
SELECT 'KEYVAL ctl_remote_os_authent=' ||
       CASE WHEN UPPER(value)='FALSE' THEN 'PASS' ELSE 'FAIL' END
FROM   v$parameter WHERE name='remote_os_authent';
SELECT 'KEYVAL ctl_o7_dict_accessibility=' ||
       CASE WHEN UPPER(value)='FALSE' THEN 'PASS' ELSE 'FAIL' END
FROM   v$parameter WHERE name='o7_dictionary_accessibility';
SELECT 'KEYVAL ctl_sql92_security=' ||
       CASE WHEN UPPER(value)='TRUE' THEN 'PASS' ELSE 'FAIL' END
FROM   v$parameter WHERE name='sql92_security';
SELECT 'KEYVAL ctl_sec_max_failed_logins=' ||
       CASE WHEN TO_NUMBER(NVL(value,'0')) BETWEEN 1 AND 10 THEN 'PASS' ELSE 'FAIL' END
FROM   v$parameter WHERE name='sec_max_failed_login_attempts';
SELECT 'KEYVAL ctl_audit_trail_enabled=' ||
       CASE WHEN UPPER(value) <> 'NONE' THEN 'PASS' ELSE 'FAIL' END
FROM   v$parameter WHERE name='audit_trail';
SELECT 'KEYVAL ctl_default_passwords=' ||
       CASE WHEN COUNT(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM   dba_users_with_defpwd;
SELECT 'KEYVAL ctl_public_utl_grants=' ||
       CASE WHEN COUNT(*)=0 THEN 'PASS' ELSE 'FAIL' END
FROM   dba_tab_privs
WHERE  grantee='PUBLIC'
  AND  table_name IN ('UTL_FILE','UTL_TCP','UTL_HTTP','UTL_SMTP');
SELECT 'KEYVAL default_password_accounts=' || TO_CHAR(COUNT(*))
FROM   dba_users_with_defpwd;
SET HEADING ON

PROMPT === security_baseline_check.sql complete ===
