-- license_usage_report.sql
-- TIER: T1 | OBSERVE | read-only licensable feature / option usage report
-- Run via SQLcl saved connection dba_ai_conn:  @license_usage_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Used to document what licensable options/features were in use so the
-- license/entitlement can be reclaimed/reharvested when the database is retired.
--
-- NOTE: This is operational evidence, NOT a contractual license-position statement.
-- Final license reclamation (returning entitlements, updating the CMDB / OEM, LMS
-- audit posture) is a T3 runbook action (references/runbooks.md#license-reclaim).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === CPU / core footprint (sessions_highwater is a licensing proxy) ===
COLUMN name  FORMAT A30
COLUMN value FORMAT A40
SELECT 'cpu_count'          AS name, value FROM v$parameter WHERE name = 'cpu_count'
UNION ALL
SELECT 'cpu_count_actual'   AS name, TO_CHAR(value) FROM v$osstat WHERE stat_name = 'NUM_CPUS'
UNION ALL
SELECT 'sessions_highwater' AS name, TO_CHAR(sessions_highwater) FROM v$license;

PROMPT
PROMPT === Tracked feature usage (DBA_FEATURE_USAGE_STATISTICS, currently/ever used) ===
COLUMN name              FORMAT A52
COLUMN detected_usages   FORMAT 9999990
COLUMN currently_used    FORMAT A14
COLUMN last_usage        FORMAT A20
SELECT name,
       detected_usages,
       currently_used,
       TO_CHAR(last_usage_date,'YYYY-MM-DD HH24:MI') AS last_usage
FROM   dba_feature_usage_statistics
WHERE  detected_usages > 0
ORDER  BY currently_used DESC, name;

PROMPT
PROMPT === Separately-licensable database OPTIONS in use (V$OPTION + heuristics) ===
COLUMN option_name FORMAT A40
COLUMN status      FORMAT A12
SELECT parameter AS option_name,
       DECODE(value,'TRUE','INSTALLED','FALSE','not-installed', value) AS status
FROM   v$option
WHERE  parameter IN (
         'Partitioning','OLAP','Data Mining','Advanced Compression',
         'Real Application Clusters','Real Application Testing',
         'Active Data Guard','Spatial','Label Security','Database Vault',
         'Advanced Analytics','Multitenant','Unified Auditing','Diagnostics Pack')
ORDER  BY parameter;

PROMPT
PROMPT === Multitenant footprint (PDB count drives Multitenant licensing) ===
COLUMN con_id FORMAT 9990
COLUMN name   FORMAT A30
COLUMN open_mode FORMAT A14
SELECT con_id, name, open_mode
FROM   v$pdbs
ORDER  BY con_id;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL cpu_count=' || value FROM v$parameter WHERE name = 'cpu_count';
SELECT 'KEYVAL sessions_highwater=' || TO_CHAR(sessions_highwater) FROM v$license;
SELECT 'KEYVAL features_currently_used=' || TO_CHAR(COUNT(*))
  FROM dba_feature_usage_statistics WHERE currently_used = 'TRUE';
SELECT 'KEYVAL features_ever_used=' || TO_CHAR(COUNT(*))
  FROM dba_feature_usage_statistics WHERE detected_usages > 0;
SELECT 'KEYVAL pdb_count=' || TO_CHAR(COUNT(*)) FROM v$pdbs WHERE con_id > 2;
SELECT 'KEYVAL partitioning=' ||
       (SELECT value FROM v$option WHERE parameter = 'Partitioning') FROM dual;
SET HEADING ON

PROMPT === license_usage_report.sql complete ===
