-- profile_list.sql
-- TIER: T1 | OBSERVE | read-only profile inventory + assigned-user counts
-- Run via: connect_db urac profile-list "@sql/profile_list.sql"  (dba_ai_conn)
--
-- Caller may DEFINE:
--   DEFINE PROFILE_NAME = <name>   (default _ALL_ -> every profile)
--
-- No DML/DDL. Also serves as the dry-run preview / postcheck for profile_apply.sh.
-- Stable across Oracle 19c and 23ai.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE

-- CONTRACT: caller defines PROFILE_NAME before running this file. The wrapper
-- (profile_manage.sh/.ps1 'list') ALWAYS passes "DEFINE PROFILE_NAME=<name|_ALL_>"
-- so the symbol is set and nothing prompts. Bare MCP run: prefix DEFINE PROFILE_NAME = "_ALL_".
-- No in-file hardcode, so the caller's value always wins.
SET DEFINE ON

COLUMN profile       FORMAT A30
COLUMN resource_name FORMAT A28
COLUMN limit         FORMAT A30

PROMPT === Password limits per profile (DBA_PROFILES) ===
SELECT profile, resource_name, limit
FROM   dba_profiles
WHERE  resource_type = 'PASSWORD'
  AND  ('&PROFILE_NAME' = '_ALL_' OR profile = UPPER('&PROFILE_NAME'))
ORDER  BY profile, resource_name;

PROMPT
PROMPT === Users assigned to each profile (DBA_USERS) ===
COLUMN cnt FORMAT 99990
SELECT profile, COUNT(*) AS cnt
FROM   dba_users
WHERE  ('&PROFILE_NAME' = '_ALL_' OR profile = UPPER('&PROFILE_NAME'))
GROUP  BY profile
ORDER  BY profile;

PROMPT
PROMPT === Machine-parseable existence flag ===
SET HEADING OFF
SELECT 'KEYVAL profile_exists='||
       CASE WHEN COUNT(DISTINCT profile) > 0 THEN 'YES' ELSE 'NO' END
FROM   dba_profiles
WHERE  '&PROFILE_NAME' <> '_ALL_' AND profile = UPPER('&PROFILE_NAME');
SET HEADING ON

PROMPT === profile_list.sql complete ===
