-- proxy_auth_review.sql
-- TIER: T1 | OBSERVE | read-only proxy-authentication inventory (review/verify helper)
-- Run via: connect_db urac proxy-review "@sql/proxy_auth_review.sql"  (dba_ai_conn)
--
-- Proxy authentication SETUP itself is TIER 3 (see references/runbooks.md#proxy-auth):
-- ALTER USER ... GRANT CONNECT THROUGH changes the authentication trust model. This
-- SQL is the READ-ONLY companion used for pre-flight discovery and post-change
-- verification. No DML/DDL. Stable across Oracle 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

COLUMN proxy   FORMAT A24
COLUMN client  FORMAT A24
COLUMN flags   FORMAT A40
COLUMN authentication FORMAT A16

PROMPT === Existing proxy relationships (PROXY_USERS) ===
-- FLAGS shows e.g. 'PROXY MAY ACTIVATE ALL CLIENT ROLES' / specific-role restrictions.
SELECT proxy, client, flags, authentication
FROM   proxy_users
ORDER  BY proxy, client;

PROMPT
PROMPT === Proxy relationships incl. activated roles (DBA_PROXIES; 19c & 23ai) ===
-- DBA_PROXIES exposes the role a proxy may activate for the client (one row per role
-- when restricted to specific roles; NULL/ALL when the proxy may use all client roles).
COLUMN proxy_authority FORMAT A22
SELECT client, proxy, authentication AS proxy_authority, flags
FROM   dba_proxies
ORDER  BY client, proxy;

PROMPT
PROMPT === Candidate target accounts (schema/app users that a proxy would connect through) ===
SELECT username, account_status, authentication_type, profile
FROM   dba_users
WHERE  oracle_maintained = 'N'
ORDER  BY username;

PROMPT
PROMPT === Machine-parseable counts ===
SET HEADING OFF
SELECT 'KEYVAL proxy_relationships='||TO_CHAR(COUNT(*)) FROM proxy_users;
SET HEADING ON

PROMPT === proxy_auth_review.sql complete ===
