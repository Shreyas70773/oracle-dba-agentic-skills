-- registry_patch_status.sql
-- TIER: T1 | OBSERVE | read-only SQL registry / datapatch inventory report
-- Mechanism: sqlcl-mcp (run-sql via saved connection dba_ai_conn). No SYS/SYSTEM.
-- Run:  @registry_patch_status.sql        (SQLcl)  or via SQLcl MCP run-sql.
-- Runs on Oracle 19c AND 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reports what datapatch has recorded in the SQL registry,
-- so you can confirm whether the in-database (SQL) half of an RU/OJVM/one-off patch
-- has actually been applied to the CDB root and every PDB. This is the in-DB
-- counterpart to OS-side `opatch lsinventory`.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
SET LONG 4000
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Instance / version context ===
COLUMN instance_name FORMAT A16
COLUMN version       FORMAT A16
COLUMN host_name     FORMAT A40
SELECT instance_name,
       version,
       host_name,
       status,
       database_status
FROM   v$instance;

PROMPT
PROMPT === DBA_REGISTRY (component versions/status) ===
COLUMN comp_id   FORMAT A14
COLUMN comp_name FORMAT A40
COLUMN version   FORMAT A16
COLUMN status    FORMAT A12
SELECT comp_id, comp_name, version, status
FROM   dba_registry
ORDER  BY comp_id;

PROMPT
PROMPT === DBA_REGISTRY_SQLPATCH (datapatch history; most recent first) ===
-- 19c & 23ai: this view is the authoritative record of SQL patches applied by
-- datapatch. PATCH_TYPE distinguishes RU / one-off / OJVM (where reported).
COLUMN patch_id     FORMAT 99999999999
COLUMN patch_type   FORMAT A12
COLUMN action       FORMAT A12
COLUMN status       FORMAT A14
COLUMN description  FORMAT A52
COLUMN action_time  FORMAT A20
SELECT patch_id,
       patch_type,
       action,
       status,
       TO_CHAR(action_time, 'YYYY-MM-DD HH24:MI') AS action_time,
       SUBSTR(description, 1, 52)                 AS description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Patches with a non-SUCCESS datapatch status (need attention) ===
SELECT patch_id,
       patch_type,
       action,
       status,
       TO_CHAR(action_time, 'YYYY-MM-DD HH24:MI') AS action_time
FROM   dba_registry_sqlpatch
WHERE  status NOT IN ('SUCCESS', 'SUCCESS WITH ERRORS  (see datapatch log)')
   AND status NOT LIKE 'SUCCESS%'
ORDER  BY action_time DESC;

PROMPT
PROMPT === Per-PDB datapatch coverage (multitenant; CDB_REGISTRY_SQLPATCH) ===
-- In a CDB, datapatch must run patches into EVERY open PDB. A PDB that is missing
-- the latest RU patch_id is the classic "patched binaries but PDB not datapatched"
-- gap. Falls back silently on a non-CDB / where the CDB_ view is unavailable.
COLUMN con_id    FORMAT 9999
COLUMN pdb_name  FORMAT A24
COLUMN patches   FORMAT 99999
COLUMN newest    FORMAT A20
SELECT con_id,
       (SELECT name FROM v$containers c WHERE c.con_id = s.con_id) AS pdb_name,
       COUNT(*)                                                     AS patches,
       TO_CHAR(MAX(action_time), 'YYYY-MM-DD HH24:MI')             AS newest
FROM   cdb_registry_sqlpatch s
GROUP  BY con_id
ORDER  BY con_id;

PROMPT
PROMPT === INVALID objects by owner (post-patch sanity; expect 0 after utlrp) ===
COLUMN owner       FORMAT A24
COLUMN object_type FORMAT A20
COLUMN cnt         FORMAT 999999
SELECT owner, object_type, COUNT(*) AS cnt
FROM   dba_objects
WHERE  status = 'INVALID'
GROUP  BY owner, object_type
ORDER  BY cnt DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version FROM v$instance;
SELECT 'KEYVAL sqlpatch_total=' || TO_CHAR(COUNT(*)) FROM dba_registry_sqlpatch;
SELECT 'KEYVAL sqlpatch_not_success=' || TO_CHAR(COUNT(*))
FROM   dba_registry_sqlpatch
WHERE  status NOT LIKE 'SUCCESS%';
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*))
FROM   dba_objects WHERE status = 'INVALID';
SELECT 'KEYVAL registry_components_not_valid=' || TO_CHAR(COUNT(*))
FROM   dba_registry WHERE status NOT IN ('VALID');
SET HEADING ON

PROMPT === registry_patch_status.sql complete ===
