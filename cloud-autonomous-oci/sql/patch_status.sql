-- patch_status.sql
-- TIER: T1 | OBSERVE | read-only patch / RU inventory for Autonomous + Cloud databases
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @patch_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise/Autonomous Edition.
-- No DML/DDL. No secrets.
--
-- Autonomous Database patches are AUTO-APPLIED by Oracle on the maintenance schedule;
-- this report only OBSERVES the applied inventory and the registry so an operator can
-- confirm the auto-patch landed and reconcile against the announced RU. It never patches.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Database release / RU level ===
COLUMN banner FORMAT A90
SELECT version_full AS banner FROM product_component_version WHERE ROWNUM = 1;

PROMPT
PROMPT === DBA_REGISTRY_SQLPATCH (applied RU / one-off patches) ===
COLUMN action_time   FORMAT A22
COLUMN action        FORMAT A12
COLUMN status        FORMAT A12
COLUMN description    FORMAT A60
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       patch_id, action, status,
       SUBSTR(description,1,60) AS description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Component registry validity (post-patch datapatch health) ===
COLUMN comp_id FORMAT A14
COLUMN comp_name FORMAT A44
COLUMN version FORMAT A18
COLUMN status FORMAT A12
SELECT comp_id, SUBSTR(comp_name,1,44) AS comp_name, version, status
FROM   dba_registry
ORDER  BY comp_id;

PROMPT
PROMPT === Invalid objects (a non-zero count after auto-patch warrants a UTLRP review) ===
COLUMN object_type FORMAT A24
SELECT object_type, COUNT(*) AS invalid_count
FROM   dba_objects
WHERE  status = 'INVALID'
GROUP  BY object_type
ORDER  BY invalid_count DESC;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version_full FROM product_component_version WHERE ROWNUM=1;
SELECT 'KEYVAL last_sqlpatch_time=' ||
       NVL(TO_CHAR(MAX(action_time),'YYYY-MM-DD"T"HH24:MI:SS'),'NULL')
FROM   dba_registry_sqlpatch;
SELECT 'KEYVAL last_sqlpatch_status=' ||
       NVL(MAX(status) KEEP (DENSE_RANK LAST ORDER BY action_time),'NULL')
FROM   dba_registry_sqlpatch;
SELECT 'KEYVAL registry_invalid_components=' || TO_CHAR(COUNT(*))
FROM   dba_registry WHERE status NOT IN ('VALID','OPTION OFF');
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*))
FROM   dba_objects WHERE status='INVALID';
SET HEADING ON

PROMPT === patch_status.sql complete ===
