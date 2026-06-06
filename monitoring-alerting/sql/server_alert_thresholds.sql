-- server_alert_thresholds.sql
-- TIER: T1 | OBSERVE | read-only report of in-DB Server-Generated Alert thresholds
-- Run via SQLcl saved connection dba_ai_conn:  @server_alert_thresholds.sql
-- Covers L2 task: "Monitoring template / metric extension setup" — the in-DB half.
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL here (the SET is done by the calling script's setter SQL). No secrets.
--
-- Server-Generated Alerts (DBMS_SERVER_ALERT) are the database's own metric-extension
-- mechanism: per-metric WARNING/CRITICAL thresholds evaluated by MMON, surfaced in
-- DBA_OUTSTANDING_ALERTS / DBA_ALERT_HISTORY and (if OEM is present) escalated by the
-- agent. This report shows the CURRENT thresholds so a change can be diffed before applying.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Configured Server-Generated Alert thresholds — DBA_THRESHOLDS ===
COLUMN metrics_name        FORMAT A38
COLUMN warning_operator    FORMAT A14
COLUMN warning_value       FORMAT A14
COLUMN critical_value      FORMAT A14
COLUMN object_type         FORMAT A16
COLUMN object_name         FORMAT A20
SELECT metrics_name,
       warning_operator,
       warning_value,
       critical_operator,
       critical_value,
       object_type,
       object_name,
       consecutive_occurrences AS occ
FROM   dba_thresholds
ORDER  BY metrics_name, object_name;

PROMPT
PROMPT === Currently OUTSTANDING server alerts — DBA_OUTSTANDING_ALERTS ===
COLUMN reason       FORMAT A60
COLUMN object_name  FORMAT A24
COLUMN message_type FORMAT A12
SELECT object_type,
       object_name,
       message_type,
       TO_CHAR(creation_time, 'YYYY-MM-DD HH24:MI') AS since,
       reason
FROM   dba_outstanding_alerts
ORDER  BY creation_time DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL configured_thresholds=' || TO_CHAR(COUNT(*)) FROM dba_thresholds;
SELECT 'KEYVAL outstanding_alerts='   || TO_CHAR(COUNT(*)) FROM dba_outstanding_alerts;
-- 1 if the named metric (bind via the calling script's substitution) already has a threshold.
SET HEADING ON

PROMPT === server_alert_thresholds.sql complete ===
