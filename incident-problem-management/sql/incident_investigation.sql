-- incident_investigation.sql
-- TIER: T1 | OBSERVE | read-only incident investigation / correlation report
-- Run via SQLcl saved connection dba_ai_conn:  @incident_investigation.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Correlates the incident window across alert log, ADR
-- incidents, resource pressure, recent parameter/config changes and active load so
-- a human can build the timeline for an incident investigation / RCA writeup.
--
-- Optional window override (hours back from now):  DEFINE WIN_HOURS=6
-- Resolve WIN_HOURS WITHOUT clobbering a caller value. The wrapper
-- (scripts/incident_investigation.{sh,ps1}) sends `DEFINE WIN_HOURS=<n>` BEFORE this
-- @script. The ORIGINAL bug was an unconditional `DEFINE WIN_HOURS="6"` here, which
-- runs AFTER the caller's DEFINE and forced every investigation back to a 6h window.
-- Fix: re-derive WIN_HOURS from its own current value, defaulting to 6 only when empty.
-- Portable and non-interactive on SQL*Plus and SQLcl (19c + 23ai). If run standalone
-- with no DEFINE, the engine prompts once for WIN_HOURS (press Enter for 6).
SET DEFINE ON
SET TERMOUT OFF
COLUMN win_hours_resolved NEW_VALUE WIN_HOURS NOPRINT
SELECT NVL(NULLIF('&WIN_HOURS', ''), '6') win_hours_resolved FROM dual;
SET TERMOUT ON

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Incident window: last &WIN_HOURS hours ===

PROMPT
PROMPT === Alert-log timeline in window (level<=2 or known error codes) — V$DIAG_ALERT_EXT ===
COLUMN ts            FORMAT A20
COLUMN lvl           FORMAT 9990
COLUMN message_text  FORMAT A150
SELECT TO_CHAR(CAST(originating_timestamp AS DATE), 'YYYY-MM-DD HH24:MI') AS ts,
       message_level                                                     AS lvl,
       SUBSTR(message_text, 1, 150)                                      AS message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR')
  AND  (message_level <= 2 OR REGEXP_LIKE(message_text, 'ORA-[0-9]'))
ORDER  BY originating_timestamp
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === ADR incidents in window — V$DIAG_INCIDENT ===
COLUMN incident_id FORMAT 99999990
COLUMN problem_key FORMAT A50
COLUMN create_time FORMAT A20
SELECT incident_id,
       SUBSTR(problem_key, 1, 50)                              AS problem_key,
       TO_CHAR(CAST(create_time AS DATE),'YYYY-MM-DD HH24:MI') AS create_time,
       status
FROM   v$diag_incident
WHERE  create_time > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR')
ORDER  BY create_time;

PROMPT
PROMPT === Top wait events in window — V$ACTIVE_SESSION_HISTORY (Diagnostics Pack) ===
COLUMN event       FORMAT A40
COLUMN samples     FORMAT 99999990
COLUMN est_seconds FORMAT 99999990
SELECT NVL(event, 'ON CPU')                          AS event,
       COUNT(*)                                      AS samples,
       COUNT(*)                                      AS est_seconds  -- ASH samples ~1s
FROM   v$active_session_history
WHERE  sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR')
GROUP  BY NVL(event, 'ON CPU')
ORDER  BY samples DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Top SQL by DB time in window — V$ACTIVE_SESSION_HISTORY ===
COLUMN sql_id  FORMAT A16
COLUMN samples FORMAT 99999990
SELECT sql_id, COUNT(*) AS samples
FROM   v$active_session_history
WHERE  sample_time > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR')
  AND  sql_id IS NOT NULL
GROUP  BY sql_id
ORDER  BY samples DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Recently changed (non-default) init parameters — V$PARAMETER ===
COLUMN name  FORMAT A40
COLUMN value FORMAT A60
SELECT name, SUBSTR(value, 1, 60) AS value
FROM   v$parameter
WHERE  ismodified <> 'FALSE'
ORDER  BY name;

PROMPT
PROMPT === Investigation summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL window_hours=&WIN_HOURS' FROM dual;
SELECT 'KEYVAL alert_events_in_window=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR')
  AND  (message_level <= 2 OR REGEXP_LIKE(message_text, 'ORA-[0-9]'));
SELECT 'KEYVAL incidents_in_window=' || TO_CHAR(COUNT(*))
FROM   v$diag_incident
WHERE  create_time > SYSTIMESTAMP - NUMTODSINTERVAL(&WIN_HOURS, 'HOUR');
SELECT 'KEYVAL modified_params=' || TO_CHAR(COUNT(*))
FROM   v$parameter WHERE ismodified <> 'FALSE';
SET HEADING ON

PROMPT === incident_investigation.sql complete ===
