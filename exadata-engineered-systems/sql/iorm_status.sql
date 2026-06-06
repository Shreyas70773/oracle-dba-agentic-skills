-- iorm_status.sql
-- TIER: T1 | OBSERVE | read-only IORM / resource-plan visibility from the DB side
-- Run via SQLcl saved connection dba_ai_conn:  @iorm_status.sql
-- Mechanism: sqlcl-mcp (run-sql). Read-only: no DML/DDL/secrets.
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard).
--
-- IORM has TWO layers:
--   1) inter-database / category plan  -> lives on the storage CELLS (cellcli
--      ALTER IORMPLAN). The DB cannot read it directly; see scripts/iorm_status.*
--      which runs `cellcli -e LIST IORMPLAN DETAIL`.
--   2) intra-database (Database Resource Manager / DBRM) consumer-group plan ->
--      lives IN the DB and IS what this script reports. On Exadata, DBRM also
--      drives per-consumer-group I/O shares that the cells honour.
-- This script reports the in-DB DBRM picture; pair it with the cell-side script.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Active Resource Manager plan (CDB + PDB) — V$RSRC_PLAN ===
COLUMN name        FORMAT A34
COLUMN is_top_plan FORMAT A12
COLUMN con_id      FORMAT 99990
SELECT name, is_top_plan, con_id
FROM   v$rsrc_plan
ORDER  BY con_id;

PROMPT
PROMPT === RESOURCE_MANAGER_PLAN parameter (what is scheduled vs forced) — V$PARAMETER ===
COLUMN value FORMAT A50
SELECT value FROM v$parameter WHERE name = 'resource_manager_plan';

PROMPT
PROMPT === Consumer-group directives in the active plan — V$RSRC_PLAN / DBA_RSRC_PLAN_DIRECTIVES ===
COLUMN plan            FORMAT A24
COLUMN group_or_subplan FORMAT A28
COLUMN mgmt_p1         FORMAT 9990
COLUMN util_limit      FORMAT 9990
SELECT plan,
       group_or_subplan,
       mgmt_p1,
       utilization_limit AS util_limit
FROM   dba_rsrc_plan_directives
WHERE  plan = (SELECT name FROM v$rsrc_plan WHERE is_top_plan = 'TRUE' AND con_id IN (0, 1) AND ROWNUM = 1)
ORDER  BY mgmt_p1 NULLS LAST, group_or_subplan;

PROMPT
PROMPT === Per-consumer-group runtime I/O & CPU (live pressure) — V$RSRC_CONSUMER_GROUP ===
COLUMN name             FORMAT A28
COLUMN active_sessions  FORMAT 99990
COLUMN cpu_wait_ms      FORMAT 9999999990
COLUMN io_throttle_ms   FORMAT 9999999990
SELECT name,
       active_sessions,
       cpu_wait_time          AS cpu_wait_ms,
       NVL(consumed_cpu_time,0) AS consumed_cpu_ms
FROM   v$rsrc_consumer_group
ORDER  BY active_sessions DESC;

PROMPT
PROMPT === PDB shares / caps (multitenant IORM input) — V$PDBS / DBA_CDB_RSRC_PLAN_DIRECTIVES ===
COLUMN pdb_name   FORMAT A28
COLUMN shares     FORMAT 99990
COLUMN util_limit FORMAT 9990
SELECT p.name                      AS pdb_name,
       d.shares                    AS shares,
       d.utilization_limit         AS util_limit
FROM   v$pdbs p
       LEFT JOIN dba_cdb_rsrc_plan_directives d
              ON UPPER(d.pluggable_database) = UPPER(p.name)
ORDER  BY p.name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL active_top_plan=' ||
       NVL((SELECT name FROM v$rsrc_plan WHERE is_top_plan='TRUE' AND con_id IN (0,1) AND ROWNUM=1),'NONE')
FROM dual;
SELECT 'KEYVAL rm_plan_param=' || NVL((SELECT value FROM v$parameter WHERE name='resource_manager_plan'),'NULL') FROM dual;
SELECT 'KEYVAL consumer_groups_active=' || TO_CHAR(COUNT(*)) FROM v$rsrc_consumer_group WHERE active_sessions > 0;
SET HEADING ON

PROMPT === iorm_status.sql complete ===
