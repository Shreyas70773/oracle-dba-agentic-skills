-- privilege_analysis_report.sql
-- TIER: T1 | OBSERVE | read-only privilege-analysis results report
-- Run via SQLcl saved connection dba_ai_conn:  @privilege_analysis_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (EE feature: Privilege Analysis,
-- on-by-default usable in EE since 12c; no separate option license needed in 19c+).
-- No DML/DDL. No secrets. Reports USED vs UNUSED privileges captured by a named
-- DBMS_PRIVILEGE_CAPTURE policy. Capture start/stop is the T2 wrapper; this only reads.
--
-- Pass the capture name:  DEFINE CAP_NAME=APP_LEAST_PRIV  before @ (default below).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE CAP_NAME = APP_LEAST_PRIV

PROMPT === Capture policies — DBA_PRIV_CAPTURES ===
COLUMN name        FORMAT A28
COLUMN type        FORMAT A18
COLUMN enabled     FORMAT A8
COLUMN roles       FORMAT A30
SELECT name, type, enabled, run_name
FROM   dba_priv_captures
ORDER  BY name;

PROMPT
PROMPT === USED system privileges for &CAP_NAME — DBA_USED_SYSPRIVS ===
COLUMN username   FORMAT A24
COLUMN sys_priv   FORMAT A34
SELECT username, sys_priv
FROM   dba_used_sysprivs
WHERE  capture = '&CAP_NAME'
ORDER  BY username, sys_priv
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === USED object privileges for &CAP_NAME — DBA_USED_OBJPRIVS ===
COLUMN username   FORMAT A22
COLUMN obj_priv   FORMAT A16
COLUMN object_owner FORMAT A18
COLUMN object_name  FORMAT A26
SELECT username, obj_priv, object_owner, object_name
FROM   dba_used_objprivs
WHERE  capture = '&CAP_NAME'
ORDER  BY username, object_owner, object_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === UNUSED system privileges for &CAP_NAME (revoke candidates) — DBA_UNUSED_SYSPRIVS ===
SELECT username, sys_priv
FROM   dba_unused_sysprivs
WHERE  capture = '&CAP_NAME'
ORDER  BY username, sys_priv
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === UNUSED object privileges for &CAP_NAME (revoke candidates) — DBA_UNUSED_OBJPRIVS ===
SELECT username, obj_priv, object_owner, object_name
FROM   dba_unused_objprivs
WHERE  capture = '&CAP_NAME'
ORDER  BY username, object_owner, object_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL capture_exists=' ||
       CASE WHEN COUNT(*)>0 THEN 'YES' ELSE 'NO' END
FROM   dba_priv_captures WHERE name='&CAP_NAME';
SELECT 'KEYVAL used_sysprivs=' || TO_CHAR(COUNT(*))
FROM   dba_used_sysprivs WHERE capture='&CAP_NAME';
SELECT 'KEYVAL unused_sysprivs=' || TO_CHAR(COUNT(*))
FROM   dba_unused_sysprivs WHERE capture='&CAP_NAME';
SELECT 'KEYVAL unused_objprivs=' || TO_CHAR(COUNT(*))
FROM   dba_unused_objprivs WHERE capture='&CAP_NAME';
SET HEADING ON

PROMPT === privilege_analysis_report.sql complete ===
