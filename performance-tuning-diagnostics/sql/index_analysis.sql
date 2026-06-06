-- index_analysis.sql
-- TIER: T1 | OBSERVE | read-only index strategy / health analysis report
-- Run via SQLcl saved connection dba_ai_conn:  @index_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads DBA_INDEXES / DBA_IND_COLUMNS / DBA_INDEX_USAGE etc.
-- (uses the modern DBA_INDEX_USAGE, never the deprecated V$OBJECT_USAGE — see version-notes.md).
--
-- Purpose: feed an index *strategy* decision — find unused indexes, redundant /
-- overlapping indexes, unusable/invisible indexes, missing-index candidates from
-- the optimizer's own findings, and degraded (high clustering / many leaf-block
-- splits) indexes. CREATING / DROPPING / REBUILDING indexes is structural DDL =
-- TIER 3 (references/runbooks.md#index-strategy). This script ONLY observes.
--
-- Caller DEFINEs:
--   DEFINE OWNER = <SCHEMA>          (required; UPPER-cased)
--   DEFINE TABLE_NAME = <TABLE|%>    (optional; default '%' = all tables in schema)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 230
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
SET VERIFY OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

-- OWNER and TABLE_NAME are ALWAYS supplied by the wrapper (scripts/perf_diag.* via
-- `DEFINE OWNER=... \n DEFINE TABLE_NAME=... \n @<this file>`), which also validates
-- them as identifiers. Do NOT re-DEFINE them here: an unconditional `DEFINE OWNER="&1"`
-- would clobber the wrapper-supplied value with an unset positional and break the
-- sanctioned path. TABLE_NAME defaults to '%' inside the wrapper when --table is omitted.

PROMPT === Target scope: OWNER=&OWNER  TABLE_NAME=&TABLE_NAME ===

PROMPT
PROMPT === Index inventory + state (DBA_INDEXES) ===
COLUMN index_name   FORMAT A30
COLUMN table_name   FORMAT A26
COLUMN uniqueness   FORMAT A10
COLUMN status       FORMAT A10
COLUMN visibility   FORMAT A10
COLUMN index_type   FORMAT A16
COLUMN num_rows     FORMAT 999,999,999,990
COLUMN clustering_factor FORMAT 999,999,999,990 HEADING 'CLUSTER_FACTOR'
SELECT index_name, table_name, uniqueness, status, visibility, index_type,
       num_rows, clustering_factor
FROM   dba_indexes
WHERE  owner = UPPER('&OWNER')
  AND  table_name LIKE UPPER('&TABLE_NAME')
ORDER  BY table_name, index_name;

PROMPT
PROMPT === UNUSABLE or INVISIBLE indexes (need attention / may be dead weight) ===
COLUMN index_name FORMAT A30
COLUMN table_name FORMAT A26
COLUMN status     FORMAT A10
COLUMN visibility FORMAT A10
SELECT index_name, table_name, status, visibility
FROM   dba_indexes
WHERE  owner = UPPER('&OWNER')
  AND  table_name LIKE UPPER('&TABLE_NAME')
  AND  (status <> 'VALID' OR visibility = 'INVISIBLE')
ORDER  BY status, table_name, index_name;

PROMPT
PROMPT === Index usage monitoring (DBA_INDEX_USAGE — 12.2+/19c+/23ai) ===
PROMPT === Zero/low total_access_count over a long window => DROP candidate (verify!) ===
COLUMN name              FORMAT A30 HEADING 'INDEX_NAME'
COLUMN total_access_count FORMAT 999,999,999,990 HEADING 'ACCESS_CNT'
COLUMN total_exec_count   FORMAT 999,999,999,990 HEADING 'EXEC_CNT'
COLUMN last_used          FORMAT A20
SELECT u.name,
       u.total_access_count,
       u.total_exec_count,
       TO_CHAR(u.last_used,'YYYY-MM-DD HH24:MI') AS last_used
FROM   dba_index_usage u
       JOIN dba_indexes i ON i.object_id =
            (SELECT object_id FROM dba_objects o
             WHERE o.owner = i.owner AND o.object_name = i.index_name
               AND o.object_type = 'INDEX' AND ROWNUM = 1)
WHERE  i.owner = UPPER('&OWNER')
  AND  i.table_name LIKE UPPER('&TABLE_NAME')
ORDER  BY u.total_access_count NULLS FIRST
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === REDUNDANT / OVERLAPPING indexes (leading columns are a prefix of another) ===
PROMPT === A candidate to consolidate: idx B's columns are a left-prefix of idx A. ===
COLUMN table_name   FORMAT A26
COLUMN prefix_index FORMAT A30
COLUMN super_index  FORMAT A30
COLUMN prefix_cols  FORMAT A40
WITH idx_cols AS (
  SELECT ic.table_name, ic.index_name,
         LISTAGG(ic.column_name, ',') WITHIN GROUP (ORDER BY ic.column_position) AS col_list
  FROM   dba_ind_columns ic
  WHERE  ic.table_owner = UPPER('&OWNER')
    AND  ic.table_name LIKE UPPER('&TABLE_NAME')
  GROUP  BY ic.table_name, ic.index_name
)
SELECT a.table_name,
       b.index_name AS prefix_index,
       a.index_name AS super_index,
       b.col_list   AS prefix_cols
FROM   idx_cols a
       JOIN idx_cols b
         ON a.table_name = b.table_name
        AND a.index_name <> b.index_name
        AND a.col_list LIKE b.col_list || ',%'    -- b is a strict left-prefix of a
ORDER  BY a.table_name, b.index_name;

PROMPT
PROMPT === Optimizer's OWN missing-index findings (DBA_ADVISOR_* from SQL Access/Tuning) ===
PROMPT === Surfaces 'create index' recommendations already captured by advisors. ===
COLUMN task_name FORMAT A30
COLUMN benefit   FORMAT A12
COLUMN finding   FORMAT A80
SELECT * FROM (
  SELECT r.task_name,
         TO_CHAR(r.benefit) AS benefit,
         SUBSTR(a.message,1,80) AS finding
  FROM   dba_advisor_recommendations r
         JOIN dba_advisor_actions a
           ON a.task_id = r.task_id AND a.rec_id = r.rec_id
  WHERE  a.command IN ('CREATE INDEX','ALTER INDEX')
  ORDER  BY r.benefit DESC NULLS LAST
) WHERE ROWNUM <= 50;

PROMPT
PROMPT === High clustering-factor indexes (poor physical co-location => weak range scans) ===
COLUMN index_name FORMAT A30
COLUMN table_name FORMAT A26
COLUMN cf_to_rows FORMAT 990.99 HEADING 'CF/ROWS'
SELECT i.index_name, i.table_name,
       ROUND(i.clustering_factor / NULLIF(t.num_rows,0), 2) AS cf_to_rows
FROM   dba_indexes i
       JOIN dba_tables t ON t.owner = i.owner AND t.table_name = i.table_name
WHERE  i.owner = UPPER('&OWNER')
  AND  i.table_name LIKE UPPER('&TABLE_NAME')
  AND  i.index_type = 'NORMAL'
  AND  t.num_rows > 10000
  AND  i.clustering_factor > t.num_rows * 0.5      -- CF approaching num_rows = scattered
ORDER  BY cf_to_rows DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Foreign keys with NO supporting index (lock/contention + slow delete risk) ===
COLUMN table_name      FORMAT A26
COLUMN constraint_name FORMAT A30
COLUMN fk_columns      FORMAT A50
WITH fk AS (
  SELECT c.table_name, c.constraint_name,
         LISTAGG(cc.column_name, ',') WITHIN GROUP (ORDER BY cc.position) AS fk_columns
  FROM   dba_constraints c
         JOIN dba_cons_columns cc
           ON cc.owner = c.owner AND cc.constraint_name = c.constraint_name
  WHERE  c.owner = UPPER('&OWNER')
    AND  c.table_name LIKE UPPER('&TABLE_NAME')
    AND  c.constraint_type = 'R'
  GROUP  BY c.table_name, c.constraint_name
),
idx AS (
  SELECT ic.table_name,
         LISTAGG(ic.column_name, ',') WITHIN GROUP (ORDER BY ic.column_position) AS col_list
  FROM   dba_ind_columns ic
  WHERE  ic.table_owner = UPPER('&OWNER')
    AND  ic.table_name LIKE UPPER('&TABLE_NAME')
  GROUP  BY ic.table_name, ic.index_name
)
SELECT fk.table_name, fk.constraint_name, fk.fk_columns
FROM   fk
WHERE  NOT EXISTS (
         SELECT 1 FROM idx
         WHERE idx.table_name = fk.table_name
           AND idx.col_list LIKE fk.fk_columns || '%'   -- FK cols are a left-prefix
       )
ORDER  BY fk.table_name, fk.constraint_name;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL index_count=' || TO_CHAR(COUNT(*))
FROM   dba_indexes WHERE owner = UPPER('&OWNER') AND table_name LIKE UPPER('&TABLE_NAME');
SELECT 'KEYVAL unusable_index_count=' || TO_CHAR(COUNT(*))
FROM   dba_indexes WHERE owner = UPPER('&OWNER') AND table_name LIKE UPPER('&TABLE_NAME')
  AND  status <> 'VALID';
SET HEADING ON

PROMPT === index_analysis.sql complete ===
