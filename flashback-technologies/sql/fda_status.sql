-- fda_status.sql
-- TIER: T1 | OBSERVE | report Flashback Data Archive (FDA / "Total Recall") configuration (read-only)
-- Run via: connect_db flashback fda-status "@sql/fda_status.sql"
-- Runs on Oracle 19c and 23ai, Enterprise Edition. No DML/DDL.
--
-- Shows the configured flashback archives, their tablespaces/quota/retention, which tables
-- are archive-enabled, and the default archive (if any). Used as both a standalone audit
-- and the precheck/postcheck source for fda_setup.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Flashback archives (DBA_FLASHBACK_ARCHIVE) ===
COLUMN flashback_archive_name FORMAT A30
COLUMN retention_in_days      FORMAT 99999 HEADING 'RETN_DAYS'
COLUMN status                 FORMAT A10
COLUMN create_time            FORMAT A20
SELECT flashback_archive_name,
       retention_in_days,
       status,
       TO_CHAR(create_time,'YYYY-MM-DD HH24:MI') AS create_time
FROM   dba_flashback_archive
ORDER  BY flashback_archive_name;

PROMPT
PROMPT === Tablespaces / quota backing each archive (DBA_FLASHBACK_ARCHIVE_TS) ===
COLUMN flashback_archive_name FORMAT A30
COLUMN tablespace_name        FORMAT A28
COLUMN quota_in_mb            FORMAT A14
SELECT flashback_archive_name, tablespace_name, quota_in_mb
FROM   dba_flashback_archive_ts
ORDER  BY flashback_archive_name, tablespace_name;

PROMPT
PROMPT === Archive-enabled tables (DBA_FLASHBACK_ARCHIVE_TABLES) ===
COLUMN owner_name             FORMAT A18
COLUMN table_name             FORMAT A30
COLUMN flashback_archive_name FORMAT A28
COLUMN status                 FORMAT A10
SELECT owner_name, table_name, flashback_archive_name, status
FROM   dba_flashback_archive_tables
ORDER  BY owner_name, table_name;

PROMPT
PROMPT === Machine-parseable summary ===
SET HEADING OFF
SELECT 'KEYVAL flashback_archive_count=' || TO_CHAR(COUNT(*)) FROM dba_flashback_archive;
SELECT 'KEYVAL archived_table_count='     || TO_CHAR(COUNT(*)) FROM dba_flashback_archive_tables;
SET HEADING ON

PROMPT === fda_status.sql complete ===
