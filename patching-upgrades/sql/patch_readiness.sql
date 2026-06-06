-- patch_readiness.sql
-- TIER: T1 | OBSERVE | read-only pre-patch readiness snapshot (RU / GI / OS window)
-- Mechanism: sqlcl-mcp (run-sql via saved connection dba_ai_conn). No SYS/SYSTEM.
-- One-stop "is this database safe to start a patching window?" report. Used by the
-- opatch prereq script and the OS-patching coordination script as an in-DB precheck,
-- and as the pre-flight diagnostic for the RU/GI/OJVM runbooks.
-- Runs on Oracle 19c AND 23ai, EE (single_instance + Data Guard). No DML/DDL.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Instance + database open state ===
COLUMN name FORMAT A16
COLUMN log_mode FORMAT A14
COLUMN open_mode FORMAT A12
COLUMN database_role FORMAT A18
COLUMN flashback_on FORMAT A12
SELECT d.name,
       d.log_mode,
       d.open_mode,
       d.database_role,
       d.flashback_on,
       i.version,
       i.status AS inst_status
FROM   v$database d, v$instance i;

PROMPT
PROMPT === RAC instances (single_instance => 1 row; data_guard primary shown by role above) ===
COLUMN host_name FORMAT A36
SELECT inst_id, instance_name, host_name, status
FROM   gv$instance
ORDER  BY inst_id;

PROMPT
PROMPT === Open PDBs (datapatch must reach each; RESTRICTED/MOUNTED PDBs get skipped) ===
COLUMN name FORMAT A24
COLUMN open_mode FORMAT A14
COLUMN restricted FORMAT A10
SELECT con_id, name, open_mode, restricted
FROM   v$pdbs
ORDER  BY con_id;

PROMPT
PROMPT === Guaranteed restore points (the backout anchor for a patch window) ===
COLUMN name FORMAT A30
COLUMN guarantee_flashback_database FORMAT A8
COLUMN time FORMAT A26
SELECT name,
       guarantee_flashback_database,
       TO_CHAR(time, 'YYYY-MM-DD HH24:MI:SS') AS time,
       storage_size
FROM   v$restore_point
ORDER  BY time;

PROMPT
PROMPT === Most recent successful RMAN backup age (verify a backout backup exists) ===
COLUMN backup_class FORMAT A14
COLUMN newest FORMAT A20
COLUMN age_hours FORMAT 999990.9
SELECT 'datafile' AS backup_class,
       TO_CHAR(MAX(completion_time), 'YYYY-MM-DD HH24:MI') AS newest,
       ROUND((SYSDATE - MAX(completion_time)) * 24, 1)      AS age_hours
FROM   v$backup_datafile
UNION ALL
SELECT 'archivelog',
       TO_CHAR(MAX(completion_time), 'YYYY-MM-DD HH24:MI'),
       ROUND((SYSDATE - MAX(completion_time)) * 24, 1)
FROM   v$backup_redolog;

PROMPT
PROMPT === Data Guard apply lag / transport lag (skip on single_instance) ===
-- On a primary with a standby this shows whether the standby is current enough to
-- protect the patch window. Empty on single_instance (no rows in v$dataguard_stats).
COLUMN name FORMAT A26
COLUMN value FORMAT A26
COLUMN unit FORMAT A20
SELECT name, value, unit
FROM   v$dataguard_stats
WHERE  name IN ('transport lag', 'apply lag', 'apply finish time')
ORDER  BY name;

PROMPT
PROMPT === Invalid objects now (baseline to compare against post-patch) ===
SELECT COUNT(*) AS invalid_objects_now FROM dba_objects WHERE status = 'INVALID';

PROMPT
PROMPT === KEYVAL readiness summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL db_role=' || database_role FROM v$database;
SELECT 'KEYVAL log_mode=' || log_mode FROM v$database;
SELECT 'KEYVAL flashback_on=' || flashback_on FROM v$database;
SELECT 'KEYVAL grp_count=' || TO_CHAR(COUNT(*)) FROM v$restore_point
WHERE  guarantee_flashback_database = 'YES';
SELECT 'KEYVAL last_datafile_backup_age_hours=' ||
       NVL(TO_CHAR(ROUND((SYSDATE - MAX(completion_time)) * 24, 1)), 'NULL')
FROM   v$backup_datafile;
SELECT 'KEYVAL invalid_objects=' || TO_CHAR(COUNT(*))
FROM   dba_objects WHERE status = 'INVALID';
SELECT 'KEYVAL open_pdbs=' || TO_CHAR(COUNT(*)) FROM v$pdbs WHERE open_mode LIKE 'READ WRITE%';
SET HEADING ON

PROMPT === patch_readiness.sql complete ===
