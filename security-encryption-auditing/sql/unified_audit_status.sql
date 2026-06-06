-- unified_audit_status.sql
-- TIER: T1 | OBSERVE | read-only Unified/Standard auditing configuration status
-- Run via SQLcl saved connection dba_ai_conn:  @unified_audit_status.sql
-- Runs on Oracle 19c and 23ai EE. No DML/DDL. No secrets. Used as the precheck/
-- postcheck probe for scripts/configure_unified_audit.{sh,ps1}.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Auditing mode — V$OPTION ('Unified Auditing' = TRUE means pure unified) ===
COLUMN parameter FORMAT A24
COLUMN value     FORMAT A12
SELECT parameter, value FROM v$option WHERE parameter = 'Unified Auditing';

PROMPT
PROMPT === audit_trail parameter (legacy framework state) — V$PARAMETER ===
COLUMN name FORMAT A16
COLUMN value FORMAT A24
SELECT name, value FROM v$parameter WHERE name = 'audit_trail';

PROMPT
PROMPT === All unified audit policies (defined) — AUDIT_UNIFIED_POLICIES (distinct) ===
COLUMN policy_name FORMAT A36
SELECT DISTINCT policy_name FROM audit_unified_policies ORDER BY policy_name;

PROMPT
PROMPT === ENABLED unified audit policies — AUDIT_UNIFIED_ENABLED_POLICIES ===
COLUMN policy_name    FORMAT A36
COLUMN enabled_option FORMAT A16
COLUMN entity_name    FORMAT A20
SELECT policy_name, enabled_option, entity_name, entity_type
FROM   audit_unified_enabled_policies
ORDER  BY policy_name, entity_name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL unified_auditing=' ||
       NVL((SELECT value FROM v$option WHERE parameter='Unified Auditing'),'UNKNOWN')
FROM dual;
SELECT 'KEYVAL audit_trail=' || NVL((SELECT value FROM v$parameter WHERE name='audit_trail'),'UNKNOWN')
FROM dual;
SELECT 'KEYVAL enabled_policies=' || TO_CHAR(COUNT(*)) FROM audit_unified_enabled_policies;
-- Per-policy enabled flag for idempotency probes (wrapper greps these).
SELECT 'KEYVAL policy_enabled_ORA_SECURECONFIG=' ||
       CASE WHEN COUNT(*)>0 THEN 'YES' ELSE 'NO' END
FROM   audit_unified_enabled_policies WHERE policy_name='ORA_SECURECONFIG';
SELECT 'KEYVAL policy_enabled_ORA_LOGON_FAILURES=' ||
       CASE WHEN COUNT(*)>0 THEN 'YES' ELSE 'NO' END
FROM   audit_unified_enabled_policies WHERE policy_name='ORA_LOGON_FAILURES';
SET HEADING ON

PROMPT === unified_audit_status.sql complete ===
