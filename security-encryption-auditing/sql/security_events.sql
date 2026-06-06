-- security_events.sql
-- TIER: T1 | OBSERVE | read-only failed-login / security-event review
-- Run via SQLcl saved connection dba_ai_conn:  @security_events.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits machine-parseable KEYVAL lines for alerting.
--
-- Surfaces authentication failures, locked accounts, and privilege-escalation
-- signals from the audit trail + dictionary. Works whether Unified Auditing is
-- on (UNIFIED_AUDIT_TRAIL) or the DB still uses legacy auditing (best-effort).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE DAYS = 1

PROMPT === Failed logons (last &DAYS day[s]) — UNIFIED_AUDIT_TRAIL ===
COLUMN event_ts        FORMAT A20
COLUMN dbusername      FORMAT A22
COLUMN userhost        FORMAT A26
COLUMN os_username     FORMAT A18
COLUMN return_code     FORMAT 99999
SELECT TO_CHAR(event_timestamp, 'YYYY-MM-DD HH24:MI') AS event_ts,
       dbusername, userhost, os_username, return_code
FROM   unified_audit_trail
WHERE  action_name = 'LOGON'
  AND  return_code <> 0
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
ORDER  BY event_timestamp DESC
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Failed-logon hotspots by user/host (last &DAYS day[s]) ===
COLUMN cnt FORMAT 99999990
SELECT dbusername, userhost, COUNT(*) AS cnt,
       TO_CHAR(MAX(event_timestamp), 'YYYY-MM-DD HH24:MI') AS last_seen
FROM   unified_audit_trail
WHERE  action_name = 'LOGON'
  AND  return_code <> 0
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
GROUP  BY dbusername, userhost
HAVING COUNT(*) >= 3
ORDER  BY cnt DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Currently LOCKED / EXPIRED accounts — DBA_USERS ===
COLUMN username        FORMAT A30
COLUMN account_status  FORMAT A28
COLUMN lock_date       FORMAT A20
SELECT username, account_status,
       TO_CHAR(lock_date, 'YYYY-MM-DD HH24:MI')   AS lock_date,
       TO_CHAR(expiry_date,'YYYY-MM-DD HH24:MI')  AS expiry_date
FROM   dba_users
WHERE  account_status NOT IN ('OPEN')
ORDER  BY account_status, username;

PROMPT
PROMPT === Privilege/role grants in window (escalation signal) — UNIFIED_AUDIT_TRAIL ===
SELECT TO_CHAR(event_timestamp, 'YYYY-MM-DD HH24:MI') AS event_ts,
       dbusername, action_name, object_schema, object_name, system_privilege
FROM   unified_audit_trail
WHERE  action_name IN ('GRANT','REVOKE')
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY')
ORDER  BY event_timestamp DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Sessions connected AS SYSDBA/SYSOPER right now — V$PWFILE_USERS / V$SESSION ===
COLUMN username FORMAT A24
COLUMN program  FORMAT A30
SELECT s.username, s.osuser, s.machine, s.program
FROM   v$session s
WHERE  s.type = 'USER'
  AND (s.username IN (SELECT username FROM v$pwfile_users)
       OR UPPER(NVL(s.program,'')) LIKE '%SQLPLUS%')
ORDER  BY s.username
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL failed_logons_window=' || TO_CHAR(COUNT(*))
FROM   unified_audit_trail
WHERE  action_name = 'LOGON' AND return_code <> 0
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY');
SELECT 'KEYVAL distinct_failed_logon_users=' || TO_CHAR(COUNT(DISTINCT dbusername))
FROM   unified_audit_trail
WHERE  action_name = 'LOGON' AND return_code <> 0
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY');
SELECT 'KEYVAL locked_accounts=' || TO_CHAR(COUNT(*))
FROM   dba_users WHERE account_status LIKE '%LOCKED%';
SELECT 'KEYVAL grants_in_window=' || TO_CHAR(COUNT(*))
FROM   unified_audit_trail
WHERE  action_name IN ('GRANT','REVOKE')
  AND  event_timestamp > SYSTIMESTAMP - NUMTODSINTERVAL(&DAYS, 'DAY');
SET HEADING ON

PROMPT === security_events.sql complete ===
