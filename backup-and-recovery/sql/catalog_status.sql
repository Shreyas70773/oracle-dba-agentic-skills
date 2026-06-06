-- catalog_status.sql
-- TIER: T1 | OBSERVE | read-only RMAN recovery-catalog health report
-- Run via SQLcl saved connection dba_ai_conn:  @catalog_status.sql
-- NOTE: this connects to the TARGET database to report what the target knows about
-- its catalog registration / resync state. Deep catalog-schema queries (RC_*) are
-- driven from the RMAN catalog connection inside catalog_maintenance.sh/.ps1.
-- Runs on Oracle 19c and 23ai, Enterprise Edition. No DML/DDL. No secrets.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Database identity (for catalog registration) — V$DATABASE ===
COLUMN name      FORMAT A12
COLUMN dbid      FORMAT 99999999999999
COLUMN db_role   FORMAT A18
COLUMN open_mode FORMAT A20
SELECT name                AS name,
       dbid                AS dbid,
       database_role       AS db_role,
       open_mode           AS open_mode,
       log_mode            AS log_mode
FROM   v$database;

PROMPT
PROMPT === Controlfile autobackup + RMAN-relevant settings — V$RMAN_CONFIGURATION ===
COLUMN conf_name  FORMAT A40
COLUMN value      FORMAT A80
SELECT name  AS conf_name,
       value AS value
FROM   v$rman_configuration
ORDER  BY name;

PROMPT
PROMPT === Controlfile record-keep window (resync relevance) — V$CONTROLFILE_RECORD_SECTION (key types) ===
COLUMN type FORMAT A28
SELECT type                 AS type,
       records_total        AS records_total,
       records_used         AS records_used
FROM   v$controlfile_record_section
WHERE  type IN ('BACKUP SET', 'BACKUP PIECE', 'ARCHIVED LOG',
                'BACKUP DATAFILE', 'BACKUP REDOLOG', 'BACKUP CORRUPTION')
ORDER  BY type;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL dbid=' || TO_CHAR(dbid) FROM v$database;
SELECT 'KEYVAL db_name=' || name FROM v$database;
SELECT 'KEYVAL db_role=' || database_role FROM v$database;
SET HEADING ON

PROMPT === catalog_status.sql complete ===
