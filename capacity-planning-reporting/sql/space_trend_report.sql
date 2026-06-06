-- space_trend_report.sql
-- TIER: T1 | OBSERVE | read-only space usage + growth trend report
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @space_trend_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- History source preference:
--   1) The skill's own metrics repository CPR_SPACE_SNAPSHOT (populated by the T2
--      capture_space_snapshot script) if it exists — gives long retention trend.
--   2) Falls back to AWR DBA_HIST_TBSPC_SPACE_USAGE (needs Diagnostics Pack) when
--      the repo table is absent, so the report still works out-of-the-box.
-- The report NEVER creates the repo table (that is the T3 runbook #metrics-repo).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE trend_days = 30

PROMPT === Current space allocation per tablespace (alloc vs used, autoextend headroom) ===
COLUMN tablespace_name FORMAT A30
COLUMN alloc_gb        FORMAT 999990.99
COLUMN used_gb         FORMAT 999990.99
COLUMN max_gb          FORMAT 999990.99
COLUMN used_pct_max    FORMAT 9990.99
WITH df AS (
  SELECT tablespace_name,
         SUM(bytes)                                           AS alloc_bytes,
         SUM(CASE WHEN autoextensible = 'YES'
                  THEN GREATEST(bytes, maxbytes) ELSE bytes END) AS max_bytes
  FROM   dba_data_files
  GROUP  BY tablespace_name
), used AS (
  SELECT tablespace_name, SUM(bytes) AS used_bytes
  FROM   dba_segments
  GROUP  BY tablespace_name
)
SELECT df.tablespace_name                                     AS tablespace_name,
       ROUND(df.alloc_bytes / 1073741824, 2)                  AS alloc_gb,
       ROUND(NVL(used.used_bytes, 0) / 1073741824, 2)         AS used_gb,
       ROUND(df.max_bytes / 1073741824, 2)                    AS max_gb,
       ROUND(NVL(used.used_bytes, 0) / NULLIF(df.max_bytes, 0) * 100, 2) AS used_pct_max
FROM   df LEFT JOIN used ON used.tablespace_name = df.tablespace_name
ORDER  BY used_pct_max DESC NULLS LAST;

PROMPT
PROMPT === Database total size (data + temp + redo + control) ===
COLUMN component FORMAT A18
COLUMN size_gb   FORMAT 9999990.99
SELECT 'datafiles' AS component, ROUND(SUM(bytes)/1073741824, 2) AS size_gb FROM dba_data_files
UNION ALL
SELECT 'tempfiles', ROUND(NVL(SUM(bytes),0)/1073741824, 2) FROM dba_temp_files
UNION ALL
SELECT 'redo', ROUND(NVL(SUM(bytes),0)/1073741824, 2) FROM v$log
UNION ALL
SELECT 'controlfiles', ROUND(NVL(SUM(block_size*file_size_blks),0)/1073741824, 2) FROM v$controlfile;

PROMPT
PROMPT === Per-tablespace growth trend (GB/day) over last &trend_days days ===
PROMPT === Source: CPR_SPACE_SNAPSHOT if present, else DBA_HIST_TBSPC_SPACE_USAGE ===
SET HEADING OFF
DECLARE
  l_has_repo NUMBER := 0;
  TYPE t_row IS RECORD (ts VARCHAR2(30), slope_gb_day NUMBER, latest_gb NUMBER, days_seen NUMBER);
  TYPE t_tab IS TABLE OF t_row;
  l_rows t_tab;
BEGIN
  SELECT COUNT(*) INTO l_has_repo
  FROM   all_tables
  WHERE  table_name = 'CPR_SPACE_SNAPSHOT'
    AND  owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA');

  IF l_has_repo > 0 THEN
    DBMS_OUTPUT.PUT_LINE('-- trend source: CPR_SPACE_SNAPSHOT (skill metrics repository)');
    EXECUTE IMMEDIATE q'[
      SELECT tablespace_name,
             ROUND(REGR_SLOPE(used_gb, snap_time - TRUNC(SYSDATE - :d)), 4) AS slope_gb_day,
             ROUND(MAX(used_gb) KEEP (DENSE_RANK LAST ORDER BY snap_time), 2) AS latest_gb,
             COUNT(*) AS days_seen
      FROM   cpr_space_snapshot
      WHERE  snap_time > SYSDATE - :d
      GROUP  BY tablespace_name
      HAVING COUNT(*) >= 2
      ORDER  BY slope_gb_day DESC NULLS LAST ]'
      BULK COLLECT INTO l_rows USING &trend_days, &trend_days;
  ELSE
    DBMS_OUTPUT.PUT_LINE('-- trend source: DBA_HIST_TBSPC_SPACE_USAGE (AWR; Diagnostics Pack)');
    DBMS_OUTPUT.PUT_LINE('-- (CPR_SPACE_SNAPSHOT not found — see runbook #metrics-repo to enable long-term capture)');
    BEGIN
      EXECUTE IMMEDIATE q'[
        SELECT ts.name AS tablespace_name,
               ROUND(REGR_SLOPE(h.tablespace_usedsize * dt.block_size / 1073741824,
                                CAST(sn.end_interval_time AS DATE) - TRUNC(SYSDATE - :d)), 4) AS slope_gb_day,
               ROUND(MAX(h.tablespace_usedsize * dt.block_size / 1073741824)
                     KEEP (DENSE_RANK LAST ORDER BY sn.end_interval_time), 2) AS latest_gb,
               COUNT(DISTINCT TRUNC(CAST(sn.end_interval_time AS DATE))) AS days_seen
        FROM   dba_hist_tbspc_space_usage h
        JOIN   dba_hist_snapshot sn ON sn.snap_id = h.snap_id AND sn.dbid = h.dbid
        JOIN   v$tablespace ts      ON ts.ts# = h.tablespace_id
        JOIN   dba_tablespaces dt   ON dt.tablespace_name = ts.name
        WHERE  sn.end_interval_time > SYSTIMESTAMP - NUMTODSINTERVAL(:d, 'DAY')
        GROUP  BY ts.name
        HAVING COUNT(*) >= 2
        ORDER  BY slope_gb_day DESC NULLS LAST ]'
        BULK COLLECT INTO l_rows USING &trend_days, &trend_days;
    EXCEPTION WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('-- AWR history unavailable (rc=' || SQLCODE || '); current snapshot only.');
      RETURN;
    END;
  END IF;

  DBMS_OUTPUT.PUT_LINE(RPAD('TABLESPACE',32) || RPAD('SLOPE_GB_DAY',16) ||
                       RPAD('LATEST_GB',14) || 'DAYS_SEEN');
  IF l_rows IS NOT NULL THEN
    FOR i IN 1 .. l_rows.COUNT LOOP
      DBMS_OUTPUT.PUT_LINE(
        RPAD(l_rows(i).ts, 32) ||
        RPAD(NVL(TO_CHAR(l_rows(i).slope_gb_day), 'n/a'), 16) ||
        RPAD(NVL(TO_CHAR(l_rows(i).latest_gb), 'n/a'), 14) ||
        NVL(TO_CHAR(l_rows(i).days_seen), '0'));
      IF l_rows(i).slope_gb_day IS NOT NULL THEN
        DBMS_OUTPUT.PUT_LINE('KEYVAL trend_' || l_rows(i).ts || '_gb_day=' ||
                             TO_CHAR(l_rows(i).slope_gb_day));
      END IF;
    END LOOP;
  END IF;
END;
/
SET HEADING ON

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL db_total_gb=' ||
       TO_CHAR(ROUND((SELECT NVL(SUM(bytes),0) FROM dba_data_files) / 1073741824, 2)) FROM dual;
SELECT 'KEYVAL max_ts_used_pct=' ||
       NVL(TO_CHAR(ROUND(MAX(used_percent), 2)), '0') FROM dba_tablespace_usage_metrics;
SET HEADING ON

PROMPT === space_trend_report.sql complete ===
