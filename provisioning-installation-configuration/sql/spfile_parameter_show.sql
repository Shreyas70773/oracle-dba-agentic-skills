-- TIER: T1 | OBSERVE | read-only: show a parameter's running + spfile value (no change)
-- Run via: connect_db provisioning spfile-param-show "@sql/spfile_parameter_show.sql"
-- mechanism: sqlcl-mcp
--
-- Caller DEFINEs:
--   DEFINE P_NAME = <parameter_name>   (LIKE-able; use % for prefix searches)
--
-- Used as the precheck/postcheck for spfile_parameter_set.sql and by the wrapper's
-- read-only "show" mode. Stable across 19c and 23ai.

SET FEEDBACK OFF
SET LINESIZE 200
COLUMN name          FORMAT A40
COLUMN display_value FORMAT A70
COLUMN isdefault     FORMAT A9
COLUMN isspecified   FORMAT A11

PROMPT === running (v$parameter) ===
SELECT name, display_value, isdefault
FROM   v$parameter
WHERE  name LIKE LOWER('&P_NAME')
ORDER  BY name;

PROMPT === spfile (v$spparameter) ===
SELECT sid, name, display_value, isspecified
FROM   v$spparameter
WHERE  name LIKE LOWER('&P_NAME')
ORDER  BY name, sid;
