-- tablespace_usage.sql
-- TIER: T1 | OBSERVE | read-only permanent tablespace space-usage report
-- Run via SQLcl saved connection dba_ai_conn:  @tablespace_usage.sql
-- Covers L1 task: "Tablespace space usage monitoring" (permanent tablespaces).
-- TEMP and UNDO are reported by temp_undo_usage.sql (different free-space semantics).
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- "Used %" here accounts for AUTOEXTEND: max_size is the GREATEST of current bytes
-- and the autoextend ceiling, so a tablespace that can still grow is not falsely
-- reported as full. pct_used = used / max_size.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- &1 = warn threshold %, &2 = critical threshold % (defaults if not bound).
DEFINE warn_pct = 85
DEFINE crit_pct = 95
COLUMN 1 NEW_VALUE warn_pct NOPRINT
COLUMN 2 NEW_VALUE crit_pct NOPRINT
-- Accept optional positional binds; ignore if absent.
SET VERIFY OFF

PROMPT === Permanent tablespace usage (autoextend-aware) — DBA_TABLESPACES / DBA_DATA_FILES ===
COLUMN tablespace_name FORMAT A30
COLUMN used_gb   FORMAT 999990.99
COLUMN alloc_gb  FORMAT 999990.99
COLUMN max_gb    FORMAT 999990.99
COLUMN pct_used  FORMAT 9990.99
COLUMN status    FORMAT A10
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes)                                             AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES'
                  THEN GREATEST(bytes, maxbytes)
                  ELSE bytes END)                               AS max_bytes
  FROM   dba_data_files
  GROUP  BY tablespace_name
),
fr AS (
  SELECT tablespace_name, SUM(bytes) AS free_bytes
  FROM   dba_free_space
  GROUP  BY tablespace_name
)
SELECT ts.tablespace_name                                       AS tablespace_name,
       ROUND((df.alloc_bytes - NVL(fr.free_bytes, 0)) / 1073741824, 2) AS used_gb,
       ROUND(df.alloc_bytes / 1073741824, 2)                    AS alloc_gb,
       ROUND(df.max_bytes  / 1073741824, 2)                     AS max_gb,
       ROUND(100 * (df.alloc_bytes - NVL(fr.free_bytes, 0)) / df.max_bytes, 2) AS pct_used,
       ts.status                                                AS status
FROM   dba_tablespaces ts
JOIN   df ON df.tablespace_name = ts.tablespace_name
LEFT   JOIN fr ON fr.tablespace_name = ts.tablespace_name
WHERE  ts.contents = 'PERMANENT'
ORDER  BY pct_used DESC;

PROMPT
PROMPT === Tablespaces at/over WARN threshold (&warn_pct.%) ===
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes) AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_data_files GROUP BY tablespace_name),
fr AS (SELECT tablespace_name, SUM(bytes) AS free_bytes FROM dba_free_space GROUP BY tablespace_name)
SELECT ts.tablespace_name AS tablespace_name,
       ROUND(100 * (df.alloc_bytes - NVL(fr.free_bytes,0)) / df.max_bytes, 2) AS pct_used
FROM   dba_tablespaces ts
JOIN   df ON df.tablespace_name = ts.tablespace_name
LEFT   JOIN fr ON fr.tablespace_name = ts.tablespace_name
WHERE  ts.contents = 'PERMANENT'
  AND  100 * (df.alloc_bytes - NVL(fr.free_bytes,0)) / df.max_bytes >= &warn_pct
ORDER  BY pct_used DESC;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes) AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_data_files GROUP BY tablespace_name),
fr AS (SELECT tablespace_name, SUM(bytes) AS free_bytes FROM dba_free_space GROUP BY tablespace_name),
u AS (
  SELECT ts.tablespace_name,
         100 * (df.alloc_bytes - NVL(fr.free_bytes,0)) / df.max_bytes AS pct_used
  FROM dba_tablespaces ts
  JOIN df ON df.tablespace_name = ts.tablespace_name
  LEFT JOIN fr ON fr.tablespace_name = ts.tablespace_name
  WHERE ts.contents = 'PERMANENT')
SELECT 'KEYVAL ts_max_pct_used=' || NVL(TO_CHAR(ROUND(MAX(pct_used), 2)), '0') FROM u;
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes) AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_data_files GROUP BY tablespace_name),
fr AS (SELECT tablespace_name, SUM(bytes) AS free_bytes FROM dba_free_space GROUP BY tablespace_name),
u AS (
  SELECT ts.tablespace_name,
         100 * (df.alloc_bytes - NVL(fr.free_bytes,0)) / df.max_bytes AS pct_used
  FROM dba_tablespaces ts
  JOIN df ON df.tablespace_name = ts.tablespace_name
  LEFT JOIN fr ON fr.tablespace_name = ts.tablespace_name
  WHERE ts.contents = 'PERMANENT')
SELECT 'KEYVAL ts_max_used_name=' || NVL(MAX(tablespace_name) KEEP (DENSE_RANK LAST ORDER BY pct_used), 'NONE') FROM u;
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes) AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES' THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_data_files GROUP BY tablespace_name),
fr AS (SELECT tablespace_name, SUM(bytes) AS free_bytes FROM dba_free_space GROUP BY tablespace_name),
u AS (
  SELECT ts.tablespace_name,
         100 * (df.alloc_bytes - NVL(fr.free_bytes,0)) / df.max_bytes AS pct_used
  FROM dba_tablespaces ts
  JOIN df ON df.tablespace_name = ts.tablespace_name
  LEFT JOIN fr ON fr.tablespace_name = ts.tablespace_name
  WHERE ts.contents = 'PERMANENT')
SELECT 'KEYVAL ts_over_crit_count=' || TO_CHAR(COUNT(*)) FROM u WHERE pct_used >= &crit_pct;
SET HEADING ON

PROMPT === tablespace_usage.sql complete ===
