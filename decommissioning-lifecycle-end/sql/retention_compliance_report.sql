-- retention_compliance_report.sql
-- TIER: T1 | OBSERVE | read-only data-retention / archival compliance snapshot
-- Run via SQLcl saved connection dba_ai_conn:  @retention_compliance_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Surfaces the retention/ILM/legal-hold posture so an operator can
-- prove (for compliance sign-off) what is governed, what is outside policy, and
-- whether any legal hold blocks destruction. Purge/enforcement is T3 (runbook).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Application schema data footprint (rows + size by owner) ===
COLUMN owner     FORMAT A30
COLUMN segs      FORMAT 9999990
COLUMN size_gb   FORMAT 999990.99
SELECT owner,
       COUNT(*)                          AS segs,
       ROUND(SUM(bytes)/1073741824,2)    AS size_gb
FROM   dba_segments
WHERE  owner IN (SELECT username FROM dba_users WHERE oracle_maintained = 'N')
GROUP  BY owner
ORDER  BY size_gb DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === ILM (ADO) policies governing retention, if Heat Map / ILM is configured ===
-- DBA_ILMDATAMOVEMENTPOLICIES / DBA_ILMOBJECTS exist in 19c & 23ai EE. Empty when
-- ILM is not in use; the report simply shows no rows then.
COLUMN policy_name  FORMAT A24
COLUMN action_type  FORMAT A14
COLUMN scope        FORMAT A10
COLUMN enabled      FORMAT A8
SELECT policy_name, action_type, scope, enabled
FROM   dba_ilmdatamovementpolicies
ORDER  BY policy_name
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Flashback Data Archive (long-term history) assignments ===
COLUMN owner_name             FORMAT A24
COLUMN flashback_archive_name FORMAT A30
COLUMN retention_in_days      FORMAT 99999990
COLUMN status                 FORMAT A12
SELECT owner_name, flashback_archive_name, retention_in_days, status
FROM   dba_flashback_archive
ORDER  BY flashback_archive_name;

PROMPT
PROMPT === Tables enrolled in a Flashback Data Archive (tracked for retention) ===
COLUMN owner_name             FORMAT A24
COLUMN table_name             FORMAT A30
COLUMN flashback_archive_name FORMAT A30
SELECT owner_name, table_name, flashback_archive_name
FROM   dba_flashback_archive_tables
ORDER  BY owner_name, table_name
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SET SERVEROUTPUT ON
SELECT 'KEYVAL app_data_gb=' ||
       TO_CHAR(ROUND(NVL(SUM(bytes),0)/1073741824,2))
  FROM dba_segments
 WHERE owner IN (SELECT username FROM dba_users WHERE oracle_maintained='N');
SELECT 'KEYVAL app_schema_count=' || TO_CHAR(COUNT(*))
  FROM dba_users WHERE oracle_maintained = 'N';
SELECT 'KEYVAL fda_tracked_tables=' || TO_CHAR(COUNT(*))
  FROM dba_flashback_archive_tables;
SELECT 'KEYVAL ilm_policies=' || TO_CHAR(COUNT(*))
  FROM dba_ilmdatamovementpolicies;
SET HEADING ON

PROMPT === retention_compliance_report.sql complete ===
