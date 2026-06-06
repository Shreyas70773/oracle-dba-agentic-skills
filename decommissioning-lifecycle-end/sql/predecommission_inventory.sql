-- predecommission_inventory.sql
-- TIER: T1 | OBSERVE | read-only pre-decommission inventory + readiness snapshot
-- Run via SQLcl saved connection dba_ai_conn:  @predecommission_inventory.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for machine parsing by the wrappers.
--
-- Purpose: capture the full picture of a database BEFORE it is decommissioned so
-- the operator can prove what existed (size, users, sessions, links, jobs, DG role,
-- last backup) and confirm the system is quiescent enough to park/destroy.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Instance / database identity ===
COLUMN name        FORMAT A16
COLUMN value       FORMAT A48
SELECT 'db_name'        AS name, value FROM v$parameter WHERE name = 'db_name'
UNION ALL
SELECT 'db_unique_name' AS name, value FROM v$parameter WHERE name = 'db_unique_name'
UNION ALL
SELECT 'instance_name'  AS name, instance_name FROM v$instance
UNION ALL
SELECT 'host_name'      AS name, host_name      FROM v$instance
UNION ALL
SELECT 'version'        AS name, version        FROM v$instance
UNION ALL
SELECT 'database_role'  AS name, database_role  FROM v$database
UNION ALL
SELECT 'open_mode'      AS name, open_mode      FROM v$database
UNION ALL
SELECT 'log_mode'       AS name, log_mode       FROM v$database;

PROMPT
PROMPT === Data Guard configuration (standby destinations, if any) ===
COLUMN dest_id   FORMAT 9990
COLUMN dest_name FORMAT A22
COLUMN status    FORMAT A12
COLUMN type      FORMAT A12
COLUMN destination FORMAT A40
SELECT dest_id, dest_name, status, target AS type, destination
FROM   v$archive_dest
WHERE  target = 'STANDBY'
ORDER  BY dest_id;

PROMPT
PROMPT === Total database size (datafiles + tempfiles), GB ===
COLUMN seg_class FORMAT A16
COLUMN size_gb   FORMAT 999990.99
SELECT 'datafiles'  AS seg_class, ROUND(SUM(bytes)/1073741824,2) AS size_gb FROM dba_data_files
UNION ALL
SELECT 'tempfiles'  AS seg_class, ROUND(SUM(bytes)/1073741824,2) AS size_gb FROM dba_temp_files;

PROMPT
PROMPT === Non-default schemas (potential data owners) ===
COLUMN username   FORMAT A30
COLUMN account_status FORMAT A18
COLUMN created    FORMAT A20
SELECT username,
       account_status,
       TO_CHAR(created,'YYYY-MM-DD HH24:MI') AS created
FROM   dba_users
WHERE  oracle_maintained = 'N'
ORDER  BY username;

PROMPT
PROMPT === Active (non-background) sessions — must be drained before shutdown ===
COLUMN username FORMAT A24
COLUMN machine  FORMAT A30
COLUMN sessions FORMAT 999990
SELECT NVL(username,'(internal)') AS username,
       machine,
       COUNT(*) AS sessions
FROM   v$session
WHERE  type = 'USER'
GROUP  BY username, machine
ORDER  BY sessions DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Outbound database links (external dependencies to review) ===
COLUMN owner   FORMAT A24
COLUMN db_link FORMAT A30
COLUMN host    FORMAT A40
SELECT owner, db_link, host FROM dba_db_links ORDER BY owner, db_link;

PROMPT
PROMPT === Enabled scheduler jobs owned by application schemas ===
COLUMN owner    FORMAT A24
COLUMN job_name FORMAT A36
COLUMN enabled  FORMAT A8
SELECT owner, job_name, enabled
FROM   dba_scheduler_jobs
WHERE  enabled = 'TRUE'
  AND  owner NOT IN ('SYS','SYSTEM','DBSNMP','ORACLE_OCM','GSMADMIN_INTERNAL')
ORDER  BY owner, job_name
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Most recent RMAN backup (restorability anchor before decommission) ===
COLUMN newest    FORMAT A20
COLUMN age_hours FORMAT 999990.9
SELECT TO_CHAR(MAX(completion_time),'YYYY-MM-DD HH24:MI') AS newest,
       ROUND((SYSDATE - MAX(completion_time))*24,1)       AS age_hours
FROM   v$backup_datafile;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_name=' || value FROM v$parameter WHERE name = 'db_name';
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
SELECT 'KEYVAL open_mode=' || REPLACE(open_mode,' ','_') FROM v$database;
SELECT 'KEYVAL active_user_sessions=' || TO_CHAR(COUNT(*)) FROM v$session WHERE type='USER';
SELECT 'KEYVAL app_schema_count=' || TO_CHAR(COUNT(*)) FROM dba_users WHERE oracle_maintained='N';
SELECT 'KEYVAL total_size_gb=' ||
       TO_CHAR(ROUND(NVL((SELECT SUM(bytes) FROM dba_data_files),0)/1073741824,2)) FROM dual;
SELECT 'KEYVAL last_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time))*24,1)),'NULL') FROM v$backup_datafile;
SELECT 'KEYVAL db_link_count=' || TO_CHAR(COUNT(*)) FROM dba_db_links;
SET HEADING ON

PROMPT === predecommission_inventory.sql complete ===
