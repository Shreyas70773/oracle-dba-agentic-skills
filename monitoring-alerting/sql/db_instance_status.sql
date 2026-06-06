-- db_instance_status.sql
-- TIER: T1 | OBSERVE | read-only database up/down + instance availability report
-- Run via SQLcl saved connection dba_ai_conn:  @db_instance_status.sql
-- Covers L1 tasks: "Database up/down monitoring" + "Instance availability check".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits machine-parseable KEYVAL lines for alerting.
--
-- Availability semantics:
--   * v$instance.status   = STARTED|MOUNTED|OPEN|OPEN MIGRATE  (instance up)
--   * v$database.open_mode= MOUNTED|READ WRITE|READ ONLY|READ ONLY WITH APPLY
--   * database_role        distinguishes PRIMARY vs PHYSICAL/LOGICAL STANDBY (Data Guard);
--     on a standby, MOUNTED or READ ONLY WITH APPLY is the HEALTHY state, not a fault.
--   * For multitenant, v$pdbs shows each PDB's open_mode (a closed PDB is "down" for its app).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Instance availability — V$INSTANCE ===
COLUMN instance_name FORMAT A16
COLUMN host_name     FORMAT A30
COLUMN status        FORMAT A14
COLUMN startup_time  FORMAT A20
COLUMN uptime_days   FORMAT 999990.99
SELECT instance_number                                          AS inst#,
       instance_name                                            AS instance_name,
       host_name                                                AS host_name,
       status                                                   AS status,
       TO_CHAR(startup_time, 'YYYY-MM-DD HH24:MI')              AS startup_time,
       ROUND(SYSDATE - startup_time, 2)                         AS uptime_days,
       database_status                                          AS db_status
FROM   v$instance;

PROMPT
PROMPT === Database open mode + role — V$DATABASE ===
COLUMN name           FORMAT A14
COLUMN open_mode      FORMAT A24
COLUMN database_role  FORMAT A18
COLUMN protection_mode FORMAT A22
SELECT name                                                     AS name,
       open_mode                                                AS open_mode,
       database_role                                            AS database_role,
       protection_mode                                          AS protection_mode,
       log_mode                                                 AS log_mode,
       TO_CHAR(created, 'YYYY-MM-DD')                           AS created
FROM   v$database;

PROMPT
PROMPT === Pluggable databases (multitenant) — V$PDBS ===
-- 19c is CDB-by-default; 23ai is CDB-only. A RESTRICTED or MOUNTED PDB is effectively
-- "down" for application connections even though the CDB instance is OPEN.
COLUMN pdb_name   FORMAT A24
COLUMN open_mode  FORMAT A18
COLUMN restricted FORMAT A10
SELECT name                                                     AS pdb_name,
       open_mode                                                AS open_mode,
       restricted                                               AS restricted,
       TO_CHAR(open_time, 'YYYY-MM-DD HH24:MI')                 AS open_time
FROM   v$pdbs
ORDER  BY name;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL instance_status=' || status FROM v$instance;
SELECT 'KEYVAL database_status=' || database_status FROM v$instance;
SELECT 'KEYVAL open_mode=' || REPLACE(open_mode, ' ', '_') FROM v$database;
SELECT 'KEYVAL database_role=' || REPLACE(database_role, ' ', '_') FROM v$database;
-- 1 when the local instance is OPEN (primary serving) OR a standby in a healthy
-- mounted/read-only state; 0 otherwise. Downstream alerting treats 0 as a page.
SELECT 'KEYVAL instance_available=' ||
       CASE
         WHEN (SELECT status FROM v$instance) = 'OPEN' THEN '1'
         WHEN (SELECT database_role FROM v$database) <> 'PRIMARY'
              AND (SELECT status FROM v$instance) IN ('MOUNTED', 'OPEN') THEN '1'
         ELSE '0'
       END
FROM dual;
SELECT 'KEYVAL pdbs_not_open=' || TO_CHAR(COUNT(*))
FROM   v$pdbs
WHERE  open_mode NOT IN ('READ WRITE', 'READ ONLY');
SET HEADING ON

PROMPT === db_instance_status.sql complete ===
