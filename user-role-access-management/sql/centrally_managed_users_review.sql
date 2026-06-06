-- centrally_managed_users_review.sql
-- TIER: T1 | OBSERVE | read-only CMU / LDAP / AD integration status (review helper)
-- Run via: connect_db urac cmu-review "@sql/centrally_managed_users_review.sql" (dba_ai_conn)
--
-- Centrally Managed Users (CMU) directly integrates the DB with Microsoft Active
-- Directory (or a generic LDAP) so AD users/groups map to DB global users/roles.
-- SETUP is TIER 3 (wallet + DSI + ldap.ora + global schema mapping changes the auth
-- model) — see references/runbooks.md#cmu. This SQL is the read-only companion used
-- for pre-flight discovery and verification only. No DML/DDL.
-- Stable across Oracle 19c and 23ai (CMU first GA in 18c; broadly used on 19c/23ai).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

COLUMN name  FORMAT A40
COLUMN value FORMAT A80

PROMPT === LDAP / directory init parameters ===
SELECT name, value
FROM   v$parameter
WHERE  name IN ('ldap_directory_access','ldap_directory_sysauth')
ORDER  BY name;

PROMPT
PROMPT === Existing GLOBAL users (mapped to the directory) — DBA_USERS ===
COLUMN username FORMAT A30
COLUMN authentication_type FORMAT A18
SELECT username, account_status, authentication_type
FROM   dba_users
WHERE  authentication_type = 'GLOBAL'
ORDER  BY username;

PROMPT
PROMPT === Global role / schema mappings (USER objects with global clause) ===
-- DBA_USERS.external_name carries the DN for exclusively-mapped global users.
COLUMN external_name FORMAT A70
SELECT username, external_name
FROM   dba_users
WHERE  external_name IS NOT NULL
ORDER  BY username;

PROMPT
PROMPT === Global roles available for shared mapping (DBA_ROLES) ===
COLUMN role FORMAT A30
SELECT role, authentication_type
FROM   dba_roles
WHERE  authentication_type = 'GLOBAL'
ORDER  BY role;

PROMPT
PROMPT === Machine-parseable status ===
SET HEADING OFF
SELECT 'KEYVAL ldap_directory_access='||NVL(value,'NONE')
FROM   v$parameter WHERE name = 'ldap_directory_access';
SELECT 'KEYVAL global_users='||TO_CHAR(COUNT(*)) FROM dba_users WHERE authentication_type='GLOBAL';
SELECT 'KEYVAL global_roles='||TO_CHAR(COUNT(*)) FROM dba_roles WHERE authentication_type='GLOBAL';
SET HEADING ON

PROMPT === centrally_managed_users_review.sql complete ===
