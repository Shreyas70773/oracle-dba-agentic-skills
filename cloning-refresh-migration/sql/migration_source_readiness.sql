-- TIER: T1 | OBSERVE | read-only source-database readiness report for migration (ZDM / XTTS / GG)
-- Run via SQLcl through the saved named connection dba_ai_conn:
--   connect_db cloning migration-readiness "@sql/migration_source_readiness.sql"
--
-- Purpose: a single read-only readiness snapshot used by ZDM, XTTS, heterogeneous,
-- and endian-conversion runbooks. Surfaces the facts a migration architect must know
-- BEFORE planning a move: version/edition, size, characterset, COMPATIBLE, archivelog
-- mode, TDE state, components/options in use, invalid objects, and unsupported types
-- that block transportable/logical migration. NOTHING is changed.
--
-- Works on 19c and 23ai. Where a view differs, the query degrades gracefully.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 400
SET SERVEROUTPUT ON
WHENEVER SQLERROR CONTINUE   -- a report: never abort the whole snapshot on one section

PROMPT === Migration source readiness report ===

PROMPT --- identity: version / edition / role / open mode ---
SELECT banner_full FROM v$version WHERE ROWNUM = 1;
SELECT name, db_unique_name, database_role, open_mode, log_mode, platform_name,
       cdb, force_logging
FROM   v$database;

PROMPT --- key parameters (COMPATIBLE drives transportable/redo compatibility) ---
SELECT name, value FROM v$parameter
WHERE  name IN ('compatible','db_block_size','enable_pluggable_database',
                'db_files','processes','sga_target','pga_aggregate_target')
ORDER  BY name;

PROMPT --- character set (must be compatible with target; AL32UTF8 is the safe target) ---
SELECT parameter, value FROM nls_database_parameters
WHERE  parameter IN ('NLS_CHARACTERSET','NLS_NCHAR_CHARACTERSET','NLS_RDBMS_VERSION');

PROMPT --- database size by tablespace (plan storage on target) ---
SELECT t.tablespace_name,
       ROUND(SUM(d.bytes)/1024/1024/1024,2) AS alloc_gb,
       t.bigfile, t.encrypted, t.status
FROM   dba_tablespaces t
JOIN   dba_data_files  d ON d.tablespace_name = t.tablespace_name
GROUP  BY t.tablespace_name, t.bigfile, t.encrypted, t.status
ORDER  BY alloc_gb DESC;

PROMPT --- TDE / encryption state (encrypted TS need wallet/keystore handling on migrate) ---
SELECT wrl_type, status, wallet_type, con_id
FROM   v$encryption_wallet
ORDER  BY con_id;

PROMPT --- redo generation rate (sizing for GoldenGate / online replication windows) ---
SELECT TO_CHAR(first_time,'YYYY-MM-DD') AS day,
       COUNT(*) AS log_switches,
       ROUND(SUM(blocks*block_size)/1024/1024/1024,2) AS redo_gb
FROM   v$archived_log
WHERE  first_time > SYSDATE - 7 AND dest_id = 1
GROUP  BY TO_CHAR(first_time,'YYYY-MM-DD')
ORDER  BY day;

PROMPT --- invalid objects (recompile before migration to avoid post-cutover noise) ---
SELECT owner, object_type, COUNT(*) AS invalid_cnt
FROM   dba_objects WHERE status = 'INVALID'
GROUP  BY owner, object_type ORDER BY invalid_cnt DESC FETCH FIRST 30 ROWS ONLY;

PROMPT --- options/components in use (some block transportable or need target parity) ---
SELECT comp_name, version, status FROM dba_registry ORDER BY comp_name;

PROMPT --- objects that complicate transportable/logical migration (review each) ---
PROMPT     (XMLType stored as object-relational, BFILE, opaque/abstract types, etc.)
SELECT owner, data_type, COUNT(*) AS col_cnt
FROM   dba_tab_cols
WHERE  data_type IN ('BFILE','LONG','LONG RAW')
  AND  owner NOT IN ('SYS','SYSTEM','XDB','GSMADMIN_INTERNAL','AUDSYS','DBSNMP')
GROUP  BY owner, data_type ORDER BY col_cnt DESC;

PROMPT --- streams/queues/GoldenGate capture readiness (supplemental logging) ---
SELECT supplemental_log_data_min AS min_supp,
       supplemental_log_data_pk  AS pk_supp,
       supplemental_log_data_ui  AS ui_supp,
       supplemental_log_data_all AS all_supp
FROM   v$database;

PROMPT === Migration source readiness report complete ===
