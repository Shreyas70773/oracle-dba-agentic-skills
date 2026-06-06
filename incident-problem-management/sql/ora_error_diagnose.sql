-- ora_error_diagnose.sql
-- TIER: T1 | OBSERVE | read-only ORA-error diagnosis from the alert log / ADR (in-DB view)
-- Run via SQLcl saved connection dba_ai_conn:  DEFINE ORA_CODE=01555 @ora_error_diagnose.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Surfaces every occurrence of a given ORA-NNNNN in the
-- alert log (V$DIAG_ALERT_EXT) plus any ADR incident it produced, so the diagnosis
-- wrapper can map the code to a Known Error (KEDB) and a recommended action.
--
-- The caller passes the numeric ORA code (no "ORA-" prefix, no leading zeros loss):
--   DEFINE ORA_CODE=00600
-- If undefined, defaults to a broad internal/critical-error scan.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Resolve the ORA_CODE substitution variable WITHOUT clobbering a caller value.
-- The wrapper (scripts/ora_error_diagnose.{sh,ps1}) sends `DEFINE ORA_CODE=<code>`
-- BEFORE this @script. The ORIGINAL bug was an unconditional `DEFINE ORA_CODE="ALL"`
-- here, which runs AFTER the caller's DEFINE and reset every diagnosis back to ALL.
-- Fix: re-derive ORA_CODE from its own current value, defaulting to 'ALL' only when
-- empty. When the caller defined it (the normal path) '&ORA_CODE' substitutes that
-- value and NVL/NULLIF keeps it; an empty value falls back to 'ALL'. Portable and
-- non-interactive on both SQL*Plus and SQLcl (19c + 23ai). If run standalone with no
-- DEFINE at all, SQL*Plus/SQLcl prompt once for ORA_CODE (press Enter for ALL).
SET DEFINE ON
SET TERMOUT OFF
COLUMN ora_code_resolved NEW_VALUE ORA_CODE NOPRINT
SELECT NVL(NULLIF('&ORA_CODE', ''), 'ALL') ora_code_resolved FROM dual;
SET TERMOUT ON
-- (A real caller passes DEFINE ORA_CODE=01555 before running this script; it is kept.)

PROMPT === Diagnosing ORA code: &ORA_CODE (alert log, last 30 days) ===

PROMPT
PROMPT === Matching alert-log messages — V$DIAG_ALERT_EXT ===
COLUMN originating_timestamp FORMAT A22
COLUMN message_level         FORMAT 99990
COLUMN component_id          FORMAT A14
COLUMN message_text          FORMAT A140
SELECT TO_CHAR(CAST(originating_timestamp AS DATE), 'YYYY-MM-DD HH24:MI') AS originating_timestamp,
       message_level,
       component_id,
       SUBSTR(message_text, 1, 140)                                      AS message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '30' DAY
  AND  ( '&ORA_CODE' = 'ALL'
         OR message_text LIKE '%ORA-&ORA_CODE.%'
         OR message_text LIKE '%ORA-0&ORA_CODE.%'
         OR message_text LIKE '%ORA-00&ORA_CODE.%' )
ORDER  BY originating_timestamp DESC
FETCH FIRST 60 ROWS ONLY;

PROMPT
PROMPT === ADR incidents linked to this error — V$DIAG_INCIDENT ===
COLUMN incident_id FORMAT 99999990
COLUMN problem_key FORMAT A52
COLUMN create_time FORMAT A22
COLUMN status      FORMAT A12
SELECT incident_id,
       SUBSTR(problem_key, 1, 52)                               AS problem_key,
       TO_CHAR(CAST(create_time AS DATE), 'YYYY-MM-DD HH24:MI') AS create_time,
       status
FROM   v$diag_incident
WHERE  ( '&ORA_CODE' = 'ALL'
         OR problem_key LIKE '%&ORA_CODE.%'
         OR problem_key LIKE '%0&ORA_CODE.%' )
ORDER  BY create_time DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === ADR home(s) for manual log review — V$DIAG_INFO ===
COLUMN name  FORMAT A30
COLUMN value FORMAT A100
SELECT name, value FROM v$diag_info WHERE name IN ('ADR Home','Diag Trace','Diag Incident','Default Trace File');

PROMPT
PROMPT === Diagnosis summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL ora_code=&ORA_CODE' FROM dual;
SELECT 'KEYVAL occurrences_30d=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '30' DAY
  AND  ( '&ORA_CODE' = 'ALL'
         OR message_text LIKE '%ORA-&ORA_CODE.%'
         OR message_text LIKE '%ORA-0&ORA_CODE.%'
         OR message_text LIKE '%ORA-00&ORA_CODE.%' );
SELECT 'KEYVAL last_seen=' ||
       NVL(TO_CHAR(MAX(CAST(originating_timestamp AS DATE)), 'YYYY-MM-DD"T"HH24:MI'), 'never')
FROM   v$diag_alert_ext
WHERE  ( '&ORA_CODE' = 'ALL'
         OR message_text LIKE '%ORA-&ORA_CODE.%'
         OR message_text LIKE '%ORA-0&ORA_CODE.%'
         OR message_text LIKE '%ORA-00&ORA_CODE.%' );
-- "Internal error" here means specifically ORA-00600 / ORA-07445 (kernel internal
-- check / process OS exception) — the codes that route to runbooks.md#ora-600-7445.
-- ORA-04031 etc. are critical but NOT internal-error class, so they are NOT flagged
-- here (the wrapper would otherwise mis-route them to the ORA-600/7445 runbook).
SELECT 'KEYVAL is_internal_error=' ||
       CASE WHEN '&ORA_CODE' IN ('600','00600','7445','07445') THEN 'true' ELSE 'false' END
FROM dual;
SET HEADING ON

PROMPT === ora_error_diagnose.sql complete ===
