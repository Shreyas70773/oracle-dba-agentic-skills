-- post_change_verify.sql
-- TIER: T1 | OBSERVE | read-only post-patch / post-upgrade verification report
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @post_change_verify.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard, CDB/PDB).
-- No DML/DDL. No secrets. Read this AFTER datapatch / AutoUpgrade / a manual upgrade to
-- confirm the change landed cleanly. It is the verification half referenced by the
-- runbooks (#upgrade-19c-23ai, #autoupgrade, #rolling-patch-rac, #standby-first-patch,
-- #fpp, #patch-conflict, #xversion-migration).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Version / mode (confirm the expected target version + READ WRITE) ===
COLUMN version_full  FORMAT A22
COLUMN open_mode     FORMAT A14
COLUMN database_role FORMAT A18
SELECT i.version_full, d.open_mode, d.database_role
FROM   v$database d CROSS JOIN v$instance i;

PROMPT
PROMPT === DBA_REGISTRY components - EVERYTHING must be VALID (or OPTION OFF) ===
COLUMN comp_id   FORMAT A14
COLUMN comp_name FORMAT A40
COLUMN version   FORMAT A16
COLUMN status    FORMAT A14
SELECT comp_id, comp_name, version, status
FROM   dba_registry
WHERE  status NOT IN ('VALID','OPTION OFF')
ORDER  BY comp_id;
PROMPT (no rows above = all components healthy)

PROMPT
PROMPT === INVALID objects remaining (run utlrp if non-zero) ===
COLUMN owner       FORMAT A30
COLUMN object_type FORMAT A20
COLUMN cnt         FORMAT 999999
SELECT owner, object_type, COUNT(*) AS cnt
FROM   dba_objects
WHERE  status='INVALID'
GROUP  BY owner, object_type
ORDER  BY cnt DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === datapatch SQL registry - latest actions and any non-SUCCESS rows ===
COLUMN action_time FORMAT A20
COLUMN patch_id    FORMAT 99999999999
COLUMN action      FORMAT A12
COLUMN status      FORMAT A12
COLUMN description FORMAT A60
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       patch_id, action, status, SUBSTR(description,1,60) AS description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === Per-PDB component health (CDB only) - a closed/lagging PDB shows here ===
COLUMN pdb_name FORMAT A24
COLUMN bad_components FORMAT 999999
SELECT (SELECT name FROM v$pdbs p WHERE p.con_id = r.con_id) AS pdb_name,
       COUNT(*) AS bad_components
FROM   cdb_registry r
WHERE  r.status NOT IN ('VALID','OPTION OFF')
GROUP  BY r.con_id
ORDER  BY r.con_id;
PROMPT (no rows above = every container has all-valid components)

PROMPT
PROMPT === Invalid PL/SQL in dictionary / DBA objects (subset that blocks normal ops) ===
COLUMN owner       FORMAT A20
COLUMN object_name FORMAT A36
COLUMN object_type FORMAT A18
SELECT owner, object_name, object_type
FROM   dba_objects
WHERE  status='INVALID'
  AND  owner IN ('SYS','SYSTEM','XDB','DBSNMP','GSMADMIN_INTERNAL','AUDSYS')
ORDER  BY owner, object_type, object_name
FETCH FIRST 40 ROWS ONLY;

PROMPT
PROMPT === Time zone file version (post-upgrade should match target home's bundled TZ) ===
SELECT 'TZ file version = ' || version AS tz FROM v$timezone_file;

PROMPT
PROMPT === Machine-parseable KEYVAL summary (drives postcheck pass/fail) ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version_full FROM v$instance;
SELECT 'KEYVAL open_mode=' || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL invalid_components=' || TO_CHAR(COUNT(*)) FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*)) FROM dba_objects WHERE status='INVALID';
SELECT 'KEYVAL sqlpatch_failures=' || TO_CHAR(COUNT(*)) FROM dba_registry_sqlpatch WHERE status<>'SUCCESS';
SET HEADING ON

PROMPT === post_change_verify.sql complete ===
