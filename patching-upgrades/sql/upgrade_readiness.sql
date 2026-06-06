-- upgrade_readiness.sql
-- TIER: T1 | OBSERVE | read-only upgrade readiness report (19c -> 23ai)
-- Run via SQLcl MCP run-sql on the saved connection dba_ai_conn:  @upgrade_readiness.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard, CDB/PDB).
-- No DML/DDL. No secrets. Pure dictionary reads. KEYVAL lines are machine-parseable.
--
-- Purpose: a fast, safe pre-upgrade snapshot the wrappers/operator read BEFORE running
-- AutoUpgrade or a manual DBUA/manual upgrade. It does NOT replace the AutoUpgrade
-- analyze phase or preupgrade.jar / autoupgrade.jar checks - it complements them with
-- a dictionary-level readiness view that is identical on both releases.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Database identity / version / mode ===
COLUMN name            FORMAT A16
COLUMN version_full    FORMAT A22
COLUMN log_mode        FORMAT A14
COLUMN open_mode       FORMAT A14
COLUMN database_role   FORMAT A18
COLUMN cdb             FORMAT A4
SELECT d.name                         AS name,
       i.version_full                 AS version_full,
       d.log_mode                     AS log_mode,
       d.open_mode                    AS open_mode,
       d.database_role                AS database_role,
       d.cdb                          AS cdb
FROM   v$database d CROSS JOIN v$instance i;

PROMPT
PROMPT === Containers (CDB root + PDB open mode / restricted) ===
COLUMN pdb_name   FORMAT A24
COLUMN open_mode  FORMAT A14
COLUMN restricted FORMAT A10
SELECT name AS pdb_name, open_mode, restricted
FROM   v$pdbs
ORDER  BY con_id;

PROMPT
PROMPT === Components & their status (DBA_REGISTRY) - all must be VALID before upgrade ===
COLUMN comp_id   FORMAT A14
COLUMN comp_name FORMAT A40
COLUMN version   FORMAT A16
COLUMN status    FORMAT A12
SELECT comp_id, comp_name, version, status
FROM   dba_registry
ORDER  BY comp_id;

PROMPT
PROMPT === INVALID objects by owner (must be minimized; run utlrp before/after) ===
COLUMN owner       FORMAT A30
COLUMN object_type FORMAT A20
COLUMN cnt         FORMAT 999999
SELECT owner, object_type, COUNT(*) AS cnt
FROM   dba_objects
WHERE  status = 'INVALID'
GROUP  BY owner, object_type
ORDER  BY cnt DESC
FETCH FIRST 30 ROWS ONLY;

PROMPT
PROMPT === DBA_REGISTRY_HISTORY (prior patches/upgrades applied) ===
COLUMN action_time FORMAT A30
COLUMN action      FORMAT A14
COLUMN version     FORMAT A16
COLUMN comments    FORMAT A30
SELECT TO_CHAR(action_time,'YYYY-MM-DD HH24:MI') AS action_time,
       action, version, comments
FROM   dba_registry_history
ORDER  BY action_time DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Tablespace free space (SYSTEM/SYSAUX/UNDO/TEMP must have headroom for catupgrd) ===
COLUMN tablespace_name FORMAT A24
COLUMN alloc_gb        FORMAT 99990.99
COLUMN free_gb         FORMAT 99990.99
COLUMN autoextend      FORMAT A10
SELECT t.tablespace_name,
       ROUND(NVL(df.bytes,0)/1073741824,2)            AS alloc_gb,
       ROUND(NVL(fs.free_bytes,0)/1073741824,2)        AS free_gb,
       NVL(ae.autoextend,'NO')                         AS autoextend
FROM   dba_tablespaces t
LEFT   JOIN (SELECT tablespace_name, SUM(bytes) bytes FROM dba_data_files GROUP BY tablespace_name) df
       ON df.tablespace_name = t.tablespace_name
LEFT   JOIN (SELECT tablespace_name, SUM(bytes) free_bytes FROM dba_free_space GROUP BY tablespace_name) fs
       ON fs.tablespace_name = t.tablespace_name
LEFT   JOIN (SELECT tablespace_name, 'YES' autoextend FROM dba_data_files WHERE autoextensible='YES' GROUP BY tablespace_name) ae
       ON ae.tablespace_name = t.tablespace_name
WHERE  t.tablespace_name IN ('SYSTEM','SYSAUX','UNDOTBS1','UNDOTBS2','TEMP')
ORDER  BY t.tablespace_name;

PROMPT
PROMPT === Deprecated / obsolete-on-upgrade signals (informational) ===
COLUMN parameter FORMAT A40
COLUMN value     FORMAT A40
-- Non-default underscore params and known-removed params are a common upgrade snag.
SELECT name AS parameter, SUBSTR(value,1,40) AS value
FROM   v$parameter
WHERE  isdefault = 'FALSE'
  AND  (name LIKE '\_%' ESCAPE '\' OR name IN ('event','utl_file_dir','sec_case_sensitive_logon'))
ORDER  BY name;

PROMPT
PROMPT === Time zone file version (target must be >= source; AutoUpgrade can adjust) ===
COLUMN tz FORMAT A40
SELECT 'DST timezone file version = ' || version AS tz FROM v$timezone_file;

PROMPT
PROMPT === National character set (AL16UTF16 expected; UTF8 vs AL32UTF8 matters) ===
SELECT parameter, value FROM nls_database_parameters
WHERE  parameter IN ('NLS_CHARACTERSET','NLS_NCHAR_CHARACTERSET');

PROMPT
PROMPT === Machine-parseable KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version_full FROM v$instance;
SELECT 'KEYVAL cdb=' || cdb FROM v$database;
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*)) FROM dba_objects WHERE status='INVALID';
SELECT 'KEYVAL invalid_components=' || TO_CHAR(COUNT(*)) FROM dba_registry WHERE status NOT IN ('VALID','OPTION OFF');
SELECT 'KEYVAL log_mode=' || log_mode FROM v$database;
SELECT 'KEYVAL pdb_count=' || TO_CHAR(COUNT(*)) FROM v$pdbs;
SELECT 'KEYVAL tz_file_version=' || TO_CHAR(version) FROM v$timezone_file;
SET HEADING ON

PROMPT === upgrade_readiness.sql complete ===
