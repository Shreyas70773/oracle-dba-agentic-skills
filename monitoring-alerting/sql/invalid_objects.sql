-- invalid_objects.sql
-- TIER: T1 | OBSERVE | read-only invalid object monitor
-- Run via SQLcl saved connection dba_ai_conn (SQLcl MCP run-sql):  @invalid_objects.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. Pure inventory of INVALID objects. Does NOT recompile (recompiling
-- is a T2 action and is intentionally out of scope here — surface, do not act).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Invalid objects by owner / type — DBA_OBJECTS ===
COLUMN owner       FORMAT A24
COLUMN object_type FORMAT A20
COLUMN cnt         FORMAT 99999990
SELECT owner,
       object_type,
       COUNT(*) AS cnt
FROM   dba_objects
WHERE  status = 'INVALID'
GROUP  BY owner, object_type
ORDER  BY cnt DESC, owner, object_type
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Detailed invalid objects (excluding recycle bin) — DBA_OBJECTS ===
COLUMN object_name FORMAT A40
COLUMN object_type FORMAT A18
COLUMN last_ddl    FORMAT A18
SELECT owner,
       object_name,
       object_type,
       TO_CHAR(last_ddl_time, 'YYYY-MM-DD HH24:MI') AS last_ddl
FROM   dba_objects
WHERE  status = 'INVALID'
  AND  object_name NOT LIKE 'BIN$%'
ORDER  BY owner, object_type, object_name
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Unusable indexes / index partitions — DBA_INDEXES / DBA_IND_PARTITIONS ===
COLUMN index_name FORMAT A40
SELECT owner, index_name, 'INDEX' AS kind, status
FROM   dba_indexes
WHERE  status = 'UNUSABLE'
UNION ALL
SELECT index_owner, index_name, 'INDEX PARTITION' AS kind, status
FROM   dba_ind_partitions
WHERE  status = 'UNUSABLE'
ORDER  BY 1, 2
FETCH FIRST 200 ROWS ONLY;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL invalid_objects_total=' || TO_CHAR(COUNT(*))
FROM   dba_objects
WHERE  status = 'INVALID' AND object_name NOT LIKE 'BIN$%';
SELECT 'KEYVAL invalid_in_oracle_maint_schemas=' || TO_CHAR(COUNT(*))
FROM   dba_objects
WHERE  status = 'INVALID'
  AND  object_name NOT LIKE 'BIN$%'
  AND  owner IN ('SYS','SYSTEM','XDB','MDSYS','CTXSYS','ORDSYS','GSMADMIN_INTERNAL','AUDSYS','DVSYS','LBACSYS','WMSYS');
SELECT 'KEYVAL invalid_in_app_schemas=' || TO_CHAR(COUNT(*))
FROM   dba_objects
WHERE  status = 'INVALID'
  AND  object_name NOT LIKE 'BIN$%'
  AND  owner NOT IN ('SYS','SYSTEM','XDB','MDSYS','CTXSYS','ORDSYS','GSMADMIN_INTERNAL','AUDSYS','DVSYS','LBACSYS','WMSYS');
SELECT 'KEYVAL unusable_indexes=' || TO_CHAR(COUNT(*)) FROM dba_indexes WHERE status = 'UNUSABLE';
SET HEADING ON

PROMPT === invalid_objects.sql complete ===
