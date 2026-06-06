-- histogram_skew_analysis.sql
-- TIER: T1 | OBSERVE | read-only histogram & column data-skew analysis report
-- Run via SQLcl saved connection dba_ai_conn:  @histogram_skew_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads DBA_TAB_COL_STATISTICS / DBA_TAB_HISTOGRAMS etc.
--
-- Purpose: for a given schema (and optional table) report which columns are
-- skewed, which have histograms, the histogram type/bucket counts, and columns
-- that look skewed but have NO histogram (candidate fixes) or have a histogram
-- they probably don't need. GATHERING stats / histograms is TIER 2 (see
-- scripts/gather_stats.* if present) or TIER 3 for production-wide method_opt
-- changes (references/runbooks.md#histogram-skew). This script ONLY observes.
--
-- Caller DEFINEs:
--   DEFINE OWNER = <SCHEMA>          (required; UPPER-cased)
--   DEFINE TABLE_NAME = <TABLE|%>    (optional; default '%' = all tables in schema)

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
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

PROMPT === Target scope ===
PROMPT OWNER=&OWNER  TABLE_NAME=&TABLE_NAME

PROMPT
PROMPT === Column statistics + histogram presence (DBA_TAB_COL_STATISTICS) ===
PROMPT === skew signal: num_distinct low vs num_rows AND/OR density << 1/NDV ===
COLUMN table_name  FORMAT A26
COLUMN column_name FORMAT A26
COLUMN num_rows    FORMAT 999,999,999,990
COLUMN ndv         FORMAT 999,999,990 HEADING 'NUM_DISTINCT'
COLUMN num_nulls   FORMAT 999,999,990
COLUMN density     FORMAT 90.999999
COLUMN histogram   FORMAT A16
SELECT cs.table_name,
       cs.column_name,
       t.num_rows,
       cs.num_distinct AS ndv,
       cs.num_nulls,
       cs.density,
       cs.histogram
FROM   dba_tab_col_statistics cs
       JOIN dba_tables t
         ON t.owner = cs.owner AND t.table_name = cs.table_name
WHERE  cs.owner = UPPER('&OWNER')
  AND  cs.table_name LIKE UPPER('&TABLE_NAME')
  AND  cs.histogram <> 'NONE'
ORDER  BY cs.table_name, cs.column_name;

PROMPT
PROMPT === Histogram detail: type + bucket count (DBA_TAB_HISTOGRAMS) ===
PROMPT === FREQUENCY/TOP-FREQUENCY = exact skew; HEIGHT BALANCED/HYBRID = sampled skew ===
COLUMN table_name  FORMAT A26
COLUMN column_name FORMAT A26
COLUMN histogram   FORMAT A16
COLUMN buckets     FORMAT 999,990
SELECT cs.table_name,
       cs.column_name,
       cs.histogram,
       COUNT(h.endpoint_number) AS buckets
FROM   dba_tab_col_statistics cs
       JOIN dba_tab_histograms h
         ON h.owner = cs.owner AND h.table_name = cs.table_name
        AND h.column_name = cs.column_name
WHERE  cs.owner = UPPER('&OWNER')
  AND  cs.table_name LIKE UPPER('&TABLE_NAME')
  AND  cs.histogram <> 'NONE'
GROUP  BY cs.table_name, cs.column_name, cs.histogram
ORDER  BY buckets DESC, cs.table_name, cs.column_name;

PROMPT
PROMPT === SKEW SUSPECTS WITHOUT a histogram (candidate gather targets) ===
PROMPT === Heuristic: indexed/predicate columns with low NDV relative to rows ===
COLUMN table_name   FORMAT A26
COLUMN column_name  FORMAT A26
COLUMN num_rows     FORMAT 999,999,999,990
COLUMN ndv          FORMAT 999,999,990 HEADING 'NUM_DISTINCT'
COLUMN ndv_ratio    FORMAT 90.99999 HEADING 'NDV/ROWS'
SELECT cs.table_name,
       cs.column_name,
       t.num_rows,
       cs.num_distinct AS ndv,
       ROUND(cs.num_distinct / NULLIF(t.num_rows,0), 5) AS ndv_ratio
FROM   dba_tab_col_statistics cs
       JOIN dba_tables t
         ON t.owner = cs.owner AND t.table_name = cs.table_name
WHERE  cs.owner = UPPER('&OWNER')
  AND  cs.table_name LIKE UPPER('&TABLE_NAME')
  AND  cs.histogram = 'NONE'
  AND  t.num_rows > 10000
  AND  cs.num_distinct BETWEEN 1 AND 254          -- low-cardinality => skew likely matters
  AND  cs.num_distinct < t.num_rows * 0.01
  -- prefer columns that are actually used in indexes (most impactful)
  AND  EXISTS (SELECT 1 FROM dba_ind_columns ic
               WHERE ic.table_owner = cs.owner
                 AND ic.table_name  = cs.table_name
                 AND ic.column_name = cs.column_name)
ORDER  BY ndv_ratio, t.num_rows DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Possibly-UNNEEDED histograms (near-unique cols — histogram adds little) ===
COLUMN table_name  FORMAT A26
COLUMN column_name FORMAT A26
COLUMN ndv_ratio   FORMAT 90.99999 HEADING 'NDV/ROWS'
SELECT cs.table_name, cs.column_name,
       ROUND(cs.num_distinct / NULLIF(t.num_rows,0), 5) AS ndv_ratio
FROM   dba_tab_col_statistics cs
       JOIN dba_tables t
         ON t.owner = cs.owner AND t.table_name = cs.table_name
WHERE  cs.owner = UPPER('&OWNER')
  AND  cs.table_name LIKE UPPER('&TABLE_NAME')
  AND  cs.histogram <> 'NONE'
  AND  t.num_rows > 0
  AND  cs.num_distinct >= t.num_rows * 0.95         -- near-unique
ORDER  BY ndv_ratio DESC
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Stats freshness for the scope (stale stats distort everything above) ===
COLUMN table_name  FORMAT A30
COLUMN num_rows    FORMAT 999,999,999,990
COLUMN last_analyzed FORMAT A20
COLUMN stale_stats FORMAT A6
SELECT t.table_name, t.num_rows,
       TO_CHAR(t.last_analyzed,'YYYY-MM-DD HH24:MI') AS last_analyzed,
       s.stale_stats
FROM   dba_tables t
       LEFT JOIN dba_tab_statistics s
         ON s.owner = t.owner AND s.table_name = t.table_name
        AND s.object_type = 'TABLE'
WHERE  t.owner = UPPER('&OWNER')
  AND  t.table_name LIKE UPPER('&TABLE_NAME')
ORDER  BY t.last_analyzed NULLS FIRST
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL histograms_present=' || TO_CHAR(COUNT(*))
FROM   dba_tab_col_statistics
WHERE  owner = UPPER('&OWNER') AND table_name LIKE UPPER('&TABLE_NAME')
  AND  histogram <> 'NONE';
SELECT 'KEYVAL stale_table_count=' || TO_CHAR(COUNT(*))
FROM   dba_tab_statistics
WHERE  owner = UPPER('&OWNER') AND table_name LIKE UPPER('&TABLE_NAME')
  AND  object_type = 'TABLE' AND stale_stats = 'YES';
SET HEADING ON

PROMPT === histogram_skew_analysis.sql complete ===
