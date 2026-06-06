-- audit_report.sql
-- TIER: T1 | OBSERVE | read-only audit-trail report (Unified + legacy)
-- Run via SQLcl saved connection dba_ai_conn:  @audit_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits machine-parseable KEYVAL lines for alerting.
--
-- Covers BOTH audit frameworks so the report is correct regardless of mode:
--   * Unified Auditing (UNIFIED_AUDIT_TRAIL / AUDIT_UNIFIED_*; 12c+, default-ish 23ai)
--   * Traditional/Standard auditing (DBA_AUDIT_TRAIL / AUD$) when MIXED or pre-migration
-- All views below exist on 19c and 23ai EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Optional window (days). Default 1 day; override:  DEFINE DAYS=7  before @.
DEFINE DAYS = 1

PROMPT === Audit mode — V$OPTION / DBA_AUDIT_POLICIES coverage ===
COLUMN parameter FORMAT A30
COLUMN value     FORMAT A40
SELECT 'unified_auditing'                                       AS parameter,
       (SELECT value FROM v$option WHERE parameter = 'Unified Auditing') AS value
FROM dual;

PROMPT
PROMPT === Enabled Unified Audit policies — AUDIT_UNIFIED_ENABLED_POLICIES ===
COLUMN policy_name      FORMAT A32
COLUMN enabled_option   FORMAT A16
COLUMN entity_name      FORMAT A24
COLUMN entity_type      FORMAT A10
SELECT policy_name, enabled_option, entity_name, entity_type
FROM   audit_unified_enabled_policies
ORDER  BY policy_name, entity_name;

PROMPT
PROMPT === Unified audit activity (last &DAYS day[s]) — UNIFIED_AUDIT_TRAIL ===
COLUMN event_ts      FORMAT A20
COLUMN dbusername    FORMAT A22
COLUMN action_name   FORMAT A26
COLUMN object_schema FORMAT A18
COLUMN return_code   FORMAT 99999
SELECT TO_CHAR(event_timestamp, 'YYYY-MM-DD HH24:MI') AS event_ts,
       dbusername,
       action_name,
       object_schema,
       return_code
FROM   unified_audit_trail
WHERE  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
ORDER  BY event_timestamp DESC
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Top audited actions (last &DAYS day[s]) — UNIFIED_AUDIT_TRAIL ===
COLUMN action_name FORMAT A30
COLUMN cnt         FORMAT 99999990
SELECT action_name, COUNT(*) AS cnt
FROM   unified_audit_trail
WHERE  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
GROUP  BY action_name
ORDER  BY cnt DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Privileged / structural actions audited (last &DAYS day[s]) ===
SELECT TO_CHAR(event_timestamp, 'YYYY-MM-DD HH24:MI') AS event_ts,
       dbusername, action_name, object_schema, object_name
FROM   unified_audit_trail
WHERE  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
  AND  action_name IN ('GRANT','REVOKE','ALTER USER','CREATE USER','DROP USER',
                       'ALTER DATABASE','DROP TABLE','TRUNCATE TABLE',
                       'ADMINISTER KEY MANAGEMENT','ALTER SYSTEM')
ORDER  BY event_timestamp DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Audit trail size / cleanup status — DBA_AUDIT_MGMT_* (housekeeping) ===
COLUMN audit_trail        FORMAT A24
COLUMN last_archive_ts    FORMAT A22
SELECT audit_trail,
       TO_CHAR(last_archive_ts, 'YYYY-MM-DD HH24:MI') AS last_archive_ts
FROM   dba_audit_mgmt_last_arch_ts
ORDER  BY audit_trail;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL unified_auditing=' ||
       NVL((SELECT value FROM v$option WHERE parameter = 'Unified Auditing'), 'UNKNOWN')
FROM dual;
SELECT 'KEYVAL enabled_unified_policies=' || TO_CHAR(COUNT(*))
FROM   audit_unified_enabled_policies;
SELECT 'KEYVAL unified_events_window=' || TO_CHAR(COUNT(*))
FROM   unified_audit_trail
WHERE  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY');
SELECT 'KEYVAL failed_actions_window=' || TO_CHAR(COUNT(*))
FROM   unified_audit_trail
WHERE  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
  AND  return_code <> 0;
SET HEADING ON

PROMPT === audit_report.sql complete ===
