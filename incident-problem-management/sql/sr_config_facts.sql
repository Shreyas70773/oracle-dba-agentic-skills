-- sr_config_facts.sql
-- TIER: T1 | OBSERVE | read-only configuration facts for an Oracle Service Request
-- Run via SQLcl saved connection dba_ai_conn:  @sr_config_facts.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Produces the environment facts Oracle Support always asks
-- for when an SR is opened: version/patch level, platform, role/topology, CDB/PDB.
-- Used by scripts/sr_log.{sh,ps1} to seed the SR draft.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Version / banner (V$VERSION) ===
COLUMN banner FORMAT A80
SELECT banner FROM v$version WHERE ROWNUM = 1;

PROMPT
PROMPT === Instance / platform / role (V$INSTANCE / V$DATABASE) ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A30
COLUMN version       FORMAT A14
COLUMN platform_name FORMAT A34
COLUMN database_role FORMAT A18
COLUMN open_mode     FORMAT A22
COLUMN cdb           FORMAT A4
SELECT i.instance_name,
       i.host_name,
       i.version,
       d.platform_name,
       d.database_role,
       d.open_mode,
       d.cdb
FROM   v$instance i CROSS JOIN v$database d;

PROMPT
PROMPT === Applied patch level (DBA_REGISTRY_SQLPATCH; latest 5) ===
-- DBMS_QOPATCH / datapatch registry. Present on 19c and 23ai.
COLUMN action_time FORMAT A22
COLUMN patch_id    FORMAT 9999999999
COLUMN action      FORMAT A12
COLUMN description  FORMAT A50
SELECT TO_CHAR(action_time, 'YYYY-MM-DD HH24:MI')  AS action_time,
       patch_id,
       action,
       SUBSTR(description, 1, 50)                  AS description
FROM   dba_registry_sqlpatch
ORDER  BY action_time DESC
FETCH FIRST 5 ROWS ONLY;

PROMPT
PROMPT === Containers (V$PDBS; CDB only — harmless empty set on non-CDB 19c) ===
COLUMN name      FORMAT A24
COLUMN open_mode FORMAT A14
SELECT name, open_mode, restricted FROM v$pdbs ORDER BY con_id;

PROMPT
PROMPT === SR config facts (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_version=' || version FROM v$instance;
SELECT 'KEYVAL db_role=' || database_role FROM v$database;
SELECT 'KEYVAL platform=' || REPLACE(platform_name, ' ', '_') FROM v$database;
SELECT 'KEYVAL is_cdb=' || cdb FROM v$database;
SELECT 'KEYVAL host=' || host_name FROM v$instance;
SET HEADING ON

PROMPT === sr_config_facts.sql complete ===
