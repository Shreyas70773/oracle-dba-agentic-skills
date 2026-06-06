-- incident_triage.sql
-- TIER: T1 | OBSERVE | read-only incident triage snapshot for an Oracle incident
-- Run via SQLcl saved connection dba_ai_conn:  @incident_triage.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits greppable KEYVAL lines for the triage wrapper to
-- classify severity and pick an acknowledgment / escalation path.
--
-- Pairs with scripts/incident_triage.{sh,ps1} (L1, T2 acknowledgment) and
-- scripts/escalate_incident.{sh,ps1} (L1, T2 escalation).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Instance / database role + status (V$INSTANCE / V$DATABASE) ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A30
COLUMN status        FORMAT A12
COLUMN db_status     FORMAT A12
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A22
SELECT i.instance_name,
       i.host_name,
       i.status,
       i.database_status        AS db_status,
       d.database_role,
       d.open_mode
FROM   v$instance i
CROSS  JOIN v$database d;

PROMPT
PROMPT === Open ADR incidents (V$DIAG_INFO has the ADR home; ADR incidents via X$/DBA views) ===
-- V$DIAG_ALERT_EXT and V$DIAG_INCIDENT are present on 19c+ and 23ai. Show recently
-- opened, not-yet-closed incidents (ORA-00600/07445 etc. land here as incidents).
COLUMN incident_id   FORMAT 99999990
COLUMN problem_key   FORMAT A46
COLUMN create_time   FORMAT A22
COLUMN status        FORMAT A12
SELECT incident_id,
       SUBSTR(problem_key, 1, 46)                              AS problem_key,
       TO_CHAR(CAST(create_time AS DATE), 'YYYY-MM-DD HH24:MI') AS create_time,
       status
FROM   v$diag_incident
WHERE  create_time > SYSTIMESTAMP - INTERVAL '7' DAY
ORDER  BY create_time DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Critical alert-log entries (last 24h) — V$DIAG_ALERT_EXT ===
COLUMN originating_timestamp FORMAT A22
COLUMN message_level         FORMAT 99990
COLUMN message_text          FORMAT A120
SELECT TO_CHAR(CAST(originating_timestamp AS DATE), 'YYYY-MM-DD HH24:MI') AS originating_timestamp,
       message_level,
       SUBSTR(message_text, 1, 120)                                      AS message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '1' DAY
  AND  (message_level <= 2 OR REGEXP_LIKE(message_text, 'ORA-0*(600|7445|4031|4030|1555|29770|29771|494|1578|600)'))
ORDER  BY originating_timestamp DESC
FETCH FIRST 40 ROWS ONLY;

PROMPT
PROMPT === Active blocking / waiting sessions (top waiters) — V$SESSION ===
COLUMN sid            FORMAT 999990
COLUMN serialn        FORMAT 999990
COLUMN username       FORMAT A18
COLUMN event          FORMAT A34
COLUMN blocking       FORMAT A10
COLUMN secs_in_wait   FORMAT 9999990
SELECT sid,
       serial#                                  AS serialn,
       username,
       SUBSTR(event, 1, 34)                     AS event,
       CASE WHEN blocking_session IS NOT NULL
            THEN TO_CHAR(blocking_session) ELSE '-' END AS blocking,
       seconds_in_wait                          AS secs_in_wait
FROM   v$session
WHERE  state = 'WAITING'
  AND  wait_class <> 'Idle'
ORDER  BY seconds_in_wait DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT
PROMPT === Triage summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL inst_status=' || status FROM v$instance;
SELECT 'KEYVAL db_role=' || database_role || ' open_mode=' || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL open_incidents_7d=' || TO_CHAR(COUNT(*))
FROM   v$diag_incident
WHERE  status NOT IN ('closed') AND create_time > SYSTIMESTAMP - INTERVAL '7' DAY;
SELECT 'KEYVAL internal_errors_24h=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '1' DAY
  AND  REGEXP_LIKE(message_text, 'ORA-0*(600|7445)');
SELECT 'KEYVAL blocked_sessions=' || TO_CHAR(COUNT(*))
FROM   v$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL longest_wait_secs=' || NVL(TO_CHAR(MAX(seconds_in_wait)), '0')
FROM   v$session WHERE state = 'WAITING' AND wait_class <> 'Idle';
-- Severity hint: internal error or instance not OPEN => SEV1; blocked sessions => SEV2; else SEV3.
SELECT 'KEYVAL severity_hint=' ||
       CASE
         WHEN (SELECT COUNT(*) FROM v$diag_alert_ext
                WHERE originating_timestamp > SYSTIMESTAMP - INTERVAL '1' DAY
                  AND REGEXP_LIKE(message_text, 'ORA-0*(600|7445)')) > 0 THEN 'SEV1'
         WHEN (SELECT status FROM v$instance) <> 'OPEN' THEN 'SEV1'
         WHEN (SELECT COUNT(*) FROM v$session WHERE blocking_session IS NOT NULL) > 0 THEN 'SEV2'
         ELSE 'SEV3'
       END
FROM dual;
SET HEADING ON

PROMPT === incident_triage.sql complete ===
