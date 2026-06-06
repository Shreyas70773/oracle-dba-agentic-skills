-- temp_undo_usage.sql
-- TIER: T1 | OBSERVE | read-only TEMP + UNDO tablespace usage report
-- Run via SQLcl saved connection dba_ai_conn:  @temp_undo_usage.sql
-- Covers L1 tasks: "Temp tablespace usage monitoring" + "Undo tablespace usage monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- TEMP and UNDO need different free-space math than permanent tablespaces:
--   * TEMP: free = total temp space - currently-used sort/hash extents
--           (V$TEMP_SPACE_HEADER + GV$TEMP_EXTENT_POOL / V$SORT_SEGMENT).
--   * UNDO: "used" is dominated by ACTIVE + UNEXPIRED extents; EXPIRED extents are
--           reusable, so high raw usage is normal and not by itself a problem.
--           The real risks are ORA-30036 (UNDO full while extending) and
--           ORA-01555 (snapshot too old) — surfaced below.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === TEMP tablespace usage — DBA_TEMP_FILES / V$TEMP_SPACE_HEADER / V$SORT_SEGMENT ===
COLUMN tablespace_name FORMAT A30
COLUMN alloc_gb FORMAT 999990.99
COLUMN max_gb   FORMAT 999990.99
COLUMN used_gb  FORMAT 999990.99
COLUMN pct_used FORMAT 9990.99
WITH tf AS (
  SELECT tablespace_name,
         SUM(bytes)                                             AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES'
                  THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM   dba_temp_files
  GROUP  BY tablespace_name
),
us AS (
  SELECT tablespace_name, NVL(SUM(used_blocks * block_size), 0) AS used_bytes
  FROM   v$sort_segment
  GROUP  BY tablespace_name
)
SELECT tf.tablespace_name                                       AS tablespace_name,
       ROUND(tf.alloc_bytes / 1073741824, 2)                    AS alloc_gb,
       ROUND(tf.max_bytes  / 1073741824, 2)                     AS max_gb,
       ROUND(NVL(us.used_bytes, 0) / 1073741824, 2)             AS used_gb,
       ROUND(100 * NVL(us.used_bytes, 0) / tf.max_bytes, 2)     AS pct_used
FROM   tf
LEFT   JOIN us ON us.tablespace_name = tf.tablespace_name
ORDER  BY pct_used DESC;

PROMPT
PROMPT === UNDO tablespace usage by extent state — DBA_UNDO_EXTENTS / DBA_DATA_FILES ===
COLUMN tablespace_name FORMAT A30
COLUMN active_gb   FORMAT 999990.99
COLUMN unexpired_gb FORMAT 999990.99
COLUMN expired_gb  FORMAT 999990.99
COLUMN max_gb      FORMAT 999990.99
COLUMN pct_in_use  FORMAT 9990.99
WITH ue AS (
  SELECT tablespace_name,
         SUM(CASE WHEN status = 'ACTIVE'    THEN bytes ELSE 0 END) AS active_bytes,
         SUM(CASE WHEN status = 'UNEXPIRED' THEN bytes ELSE 0 END) AS unexpired_bytes,
         SUM(CASE WHEN status = 'EXPIRED'   THEN bytes ELSE 0 END) AS expired_bytes
  FROM   dba_undo_extents
  GROUP  BY tablespace_name
),
df AS (
  SELECT tablespace_name,
         SUM(CASE WHEN autoextensible = 'YES'
                  THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM   dba_data_files
  GROUP  BY tablespace_name
)
SELECT df.tablespace_name                                       AS tablespace_name,
       ROUND(NVL(ue.active_bytes, 0)    / 1073741824, 2)        AS active_gb,
       ROUND(NVL(ue.unexpired_bytes, 0) / 1073741824, 2)        AS unexpired_gb,
       ROUND(NVL(ue.expired_bytes, 0)   / 1073741824, 2)        AS expired_gb,
       ROUND(df.max_bytes / 1073741824, 2)                      AS max_gb,
       ROUND(100 * (NVL(ue.active_bytes,0) + NVL(ue.unexpired_bytes,0)) / df.max_bytes, 2) AS pct_in_use
FROM   df
JOIN   ue ON ue.tablespace_name = df.tablespace_name
WHERE  df.tablespace_name IN (SELECT tablespace_name FROM dba_tablespaces WHERE contents = 'UNDO')
ORDER  BY pct_in_use DESC;

PROMPT
PROMPT === UNDO health: retention + recent ORA-01555 / out-of-space — V$UNDOSTAT ===
COLUMN tuned_retention_s FORMAT 99999990
COLUMN max_query_len_s   FORMAT 99999990
SELECT MAX(tuned_undoretention)                                 AS tuned_retention_s,
       MAX(maxquerylen)                                         AS max_query_len_s,
       SUM(ssolderrcnt)                                         AS ora01555_cnt,
       SUM(nospaceerrcnt)                                       AS nospace_cnt
FROM   v$undostat
WHERE  begin_time > SYSDATE - 1;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
WITH tf AS (
  SELECT tablespace_name,
         SUM(CASE WHEN autoextensible='YES' THEN GREATEST(bytes,maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_temp_files GROUP BY tablespace_name),
us AS (SELECT tablespace_name, NVL(SUM(used_blocks*block_size),0) AS used_bytes FROM v$sort_segment GROUP BY tablespace_name)
SELECT 'KEYVAL temp_max_pct_used=' ||
       NVL(TO_CHAR(ROUND(MAX(100*NVL(us.used_bytes,0)/tf.max_bytes),2)), '0')
FROM tf LEFT JOIN us ON us.tablespace_name = tf.tablespace_name;
WITH ue AS (
  SELECT tablespace_name,
         SUM(CASE WHEN status IN ('ACTIVE','UNEXPIRED') THEN bytes ELSE 0 END) AS inuse_bytes
  FROM dba_undo_extents GROUP BY tablespace_name),
df AS (
  SELECT tablespace_name,
         SUM(CASE WHEN autoextensible='YES' THEN GREATEST(bytes,maxbytes) ELSE bytes END) AS max_bytes
  FROM dba_data_files GROUP BY tablespace_name)
SELECT 'KEYVAL undo_max_pct_inuse=' ||
       NVL(TO_CHAR(ROUND(MAX(100*NVL(ue.inuse_bytes,0)/df.max_bytes),2)), '0')
FROM df JOIN ue ON ue.tablespace_name = df.tablespace_name
WHERE df.tablespace_name IN (SELECT tablespace_name FROM dba_tablespaces WHERE contents='UNDO');
SELECT 'KEYVAL undo_ora01555_24h=' || TO_CHAR(NVL(SUM(ssolderrcnt),0)) FROM v$undostat WHERE begin_time > SYSDATE - 1;
SELECT 'KEYVAL undo_nospace_24h='  || TO_CHAR(NVL(SUM(nospaceerrcnt),0)) FROM v$undostat WHERE begin_time > SYSDATE - 1;
SET HEADING ON

PROMPT === temp_undo_usage.sql complete ===
