-- patch_inventory.sql
-- TIER: T1 | OBSERVE | read-only in-database patch level / datapatch registry report
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @patch_inventory.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard, CDB/PDB).
-- No DML/DDL. No secrets. This reports the SQL-side patch registry (what datapatch has
-- applied INSIDE the database) - complementary to the OS-side `opatch lsinventory`
-- (binary/home patch level), which is collected by scripts/checks/patch_status.{sh,ps1}.
--
-- Why both: a patch is only fully applied when (a) opatch put it in the ORACLE_HOME AND
-- (b) datapatch ran the SQL portion into the DB. A mismatch (home patched, DB not, or
-- vice-versa) is the classic post-patch incident. This report exposes the DB half.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === DBA_REGISTRY_SQLPATCH - SQL patches applied/rolled back by datapatch ===
COLUMN action_time   FORMAT A20
COLUMN patch_id      FORMAT 99999999999
COLUMN patch_type    FORMAT A12
COLUMN action        FORMAT A12
COLUMN status        FORMAT A12
COLUMN description   FORMAT A60
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       patch_id,
       patch_type,
       action,
       status,
       SUBSTR(description,1,60)                   AS description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Patches NOT in SUCCESS state (datapatch errors to investigate) ===
COLUMN bundle_series FORMAT A18
SELECT patch_id, action, status,
       TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       SUBSTR(description,1,80)                   AS description
FROM   dba_registry_sqlpatch
WHERE  status <> 'SUCCESS'
ORDER  BY action_time DESC;

PROMPT
PROMPT === Per-PDB datapatch state (CDB only; each PDB is patched individually) ===
-- In a CDB, datapatch must succeed in CDB$ROOT, PDB$SEED and every PDB. A PDB that was
-- closed/cloned after a patch can lag - this surfaces it.
COLUMN con_name FORMAT A24
COLUMN max_action_time FORMAT A20
SELECT (SELECT name FROM v$pdbs p WHERE p.con_id = s.con_id) AS con_name,
       COUNT(*)                                              AS sqlpatch_rows,
       TO_CHAR(MAX(s.action_time),'YYYY-MM-DD HH24:MI')      AS max_action_time
FROM   cdb_registry_sqlpatch s
GROUP  BY s.con_id
ORDER  BY s.con_id;

PROMPT
PROMPT === DBA_REGISTRY_HISTORY (RU / patch / upgrade actions) ===
COLUMN action_time FORMAT A20
COLUMN action      FORMAT A14
COLUMN namespace   FORMAT A14
COLUMN version     FORMAT A16
COLUMN id          FORMAT 99999999999
COLUMN comments    FORMAT A40
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       action, namespace, version, id, SUBSTR(comments,1,40) AS comments
FROM   dba_registry_history
ORDER  BY action_time DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === Component status (post-patch all should be VALID) ===
COLUMN comp_id FORMAT A14
COLUMN version FORMAT A16
COLUMN status  FORMAT A12
SELECT comp_id, version, status FROM dba_registry ORDER BY comp_id;

PROMPT
PROMPT === Machine-parseable KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL sqlpatch_rows=' || TO_CHAR(COUNT(*)) FROM dba_registry_sqlpatch;
SELECT 'KEYVAL sqlpatch_failures=' || TO_CHAR(COUNT(*)) FROM dba_registry_sqlpatch WHERE status <> 'SUCCESS';
SELECT 'KEYVAL last_sqlpatch_time=' ||
       NVL(TO_CHAR(MAX(action_time),'YYYY-MM-DD"T"HH24:MI:SS'),'NONE') FROM dba_registry_sqlpatch;
SELECT 'KEYVAL invalid_components=' || TO_CHAR(COUNT(*)) FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');
SET HEADING ON

PROMPT === patch_inventory.sql complete ===
