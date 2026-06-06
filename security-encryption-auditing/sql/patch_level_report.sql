-- patch_level_report.sql
-- TIER: T1 | OBSERVE | read-only patch / RU level inventory for CVE assessment
-- Run via SQLcl saved connection dba_ai_conn:  @patch_level_report.sql
-- Runs on Oracle 19c and 23ai EE. No DML/DDL. No secrets. Reports the in-DB view of
-- applied patches (DBA_REGISTRY_SQLPATCH) and the registry banner so a human can
-- compare against the latest Critical Patch Update / Release Update advisory.
-- ACTUAL patch application is host-level + structural (T3) — see runbook #cve-patch.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Database version banner — PRODUCT_COMPONENT_VERSION ===
COLUMN product FORMAT A40
COLUMN version FORMAT A20
COLUMN version_full FORMAT A20
SELECT product, version, version_full
FROM   product_component_version
WHERE  product LIKE 'Oracle Database%';

PROMPT
PROMPT === Applied SQL patches (RU/RUR/one-off) — DBA_REGISTRY_SQLPATCH ===
COLUMN action_time FORMAT A20
COLUMN action      FORMAT A10
COLUMN status      FORMAT A12
COLUMN description FORMAT A60
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       patch_id, action, status, description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Registry component status — DBA_REGISTRY ===
COLUMN comp_name FORMAT A40
COLUMN version   FORMAT A16
COLUMN status    FORMAT A12
SELECT comp_name, version, status
FROM   dba_registry
ORDER  BY comp_name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version_full
FROM   product_component_version
WHERE  product LIKE 'Oracle Database%' AND ROWNUM = 1;
SELECT 'KEYVAL latest_sqlpatch_time=' ||
       NVL(TO_CHAR(MAX(action_time),'YYYY-MM-DD'),'NONE')
FROM   dba_registry_sqlpatch WHERE status='SUCCESS';
SELECT 'KEYVAL applied_patch_count=' || TO_CHAR(COUNT(*))
FROM   dba_registry_sqlpatch WHERE status='SUCCESS';
SELECT 'KEYVAL invalid_registry_components=' || TO_CHAR(COUNT(*))
FROM   dba_registry WHERE status NOT IN ('VALID');
SET HEADING ON

PROMPT === patch_level_report.sql complete ===
