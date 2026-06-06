-- enterprise_user_security_review.sql
-- TIER: T1 | OBSERVE | read-only Enterprise User Security (EUS) status (review helper)
-- Run via: connect_db urac eus-review "@sql/enterprise_user_security_review.sql" (dba_ai_conn)
--
-- Enterprise User Security (EUS) authenticates/authorizes DB users centrally via
-- Oracle Internet Directory (OID) / Oracle Unified Directory (OUD). SETUP is TIER 3
-- (DB registration with the directory, wallet, enterprise-domain & role mappings)
-- — see references/runbooks.md#eus. This SQL is the read-only companion for
-- pre-flight discovery and verification only. No DML/DDL.
-- Stable across Oracle 19c and 23ai. (Note: Oracle steers new deployments toward CMU;
-- EUS remains supported for existing OID/OUD estates.)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

COLUMN name  FORMAT A40
COLUMN value FORMAT A80

PROMPT === Directory access parameters (shared with CMU; EUS uses OID/OUD) ===
SELECT name, value
FROM   v$parameter
WHERE  name IN ('ldap_directory_access','ldap_directory_sysauth','os_authent_prefix')
ORDER  BY name;

PROMPT
PROMPT === GLOBAL (enterprise) users — schema-independent / exclusive mappings ===
COLUMN username FORMAT A30
COLUMN external_name FORMAT A70
SELECT username, account_status, external_name
FROM   dba_users
WHERE  authentication_type = 'GLOBAL'
ORDER  BY username;

PROMPT
PROMPT === GLOBAL roles (mapped from enterprise roles in the directory) ===
COLUMN role FORMAT A30
SELECT role, authentication_type
FROM   dba_roles
WHERE  authentication_type = 'GLOBAL'
ORDER  BY role;

PROMPT
PROMPT === Directory wallet / network hints (read-only sanity) ===
-- The actual wallet location/credentials live outside the DB (sqlnet.ora + wallet).
-- This only surfaces what the dictionary can see; the runbook covers ldap.ora / wallet.
SELECT 'check sqlnet.ora WALLET_LOCATION and ldap.ora on the DB host (out-of-band)' AS note
FROM   dual;

PROMPT
PROMPT === Machine-parseable status ===
SET HEADING OFF
SELECT 'KEYVAL ldap_directory_access='||NVL(value,'NONE')
FROM   v$parameter WHERE name = 'ldap_directory_access';
SELECT 'KEYVAL enterprise_global_users='||TO_CHAR(COUNT(*)) FROM dba_users WHERE authentication_type='GLOBAL';
SELECT 'KEYVAL enterprise_global_roles='||TO_CHAR(COUNT(*)) FROM dba_roles WHERE authentication_type='GLOBAL';
SET HEADING ON

PROMPT === enterprise_user_security_review.sql complete ===
