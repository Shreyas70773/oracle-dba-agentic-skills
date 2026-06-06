-- baseline_param_status.sql
-- TIER: T1 | OBSERVE | read-only current value of one initialization parameter
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE PARAM_NAME=sec_max_failed_login_attempts
--   @baseline_param_status.sql
-- Runs on Oracle 19c and 23ai EE. No secrets. Used as precheck/postcheck probe for
-- scripts/harden_baseline.{sh,ps1}. Emits a single KEYVAL line.

SET FEEDBACK OFF
SET HEADING OFF
SET PAGESIZE 0
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE PARAM_NAME = sec_max_failed_login_attempts

SELECT 'KEYVAL CURVALUE_'||name||'='||NVL(value,'<null>')
FROM   v$parameter
WHERE  name = LOWER('&PARAM_NAME');

PROMPT === baseline_param_status.sql complete ===
