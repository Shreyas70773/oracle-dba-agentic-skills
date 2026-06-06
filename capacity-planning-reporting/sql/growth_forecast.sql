-- growth_forecast.sql
-- TIER: T1 | OBSERVE | read-only growth trend analysis & forecasting (linear regression)
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @growth_forecast.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- Method: ordinary least-squares (REGR_SLOPE / REGR_INTERCEPT / REGR_R2) over the
-- daily used_gb series per tablespace. History comes from CPR_SPACE_SNAPSHOT
-- (preferred) or AWR DBA_HIST_TBSPC_SPACE_USAGE (fallback). For each tablespace it
-- reports the daily slope, R^2 confidence, projected used_gb at the forecast
-- horizon, and the estimated number of days until the tablespace reaches max_gb
-- (autoextend ceiling) — i.e. "days to full".
--
-- This is the AUTOMATED part of the "Partial" growth-forecasting capability. The
-- human-judgement part (choosing remediation, sizing the add) is the L3 capacity
-- recommendation report + runbook.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE history_days  = 60
DEFINE horizon_days  = 90
DEFINE min_points    = 5

DECLARE
  l_has_repo NUMBER := 0;
  l_src      VARCHAR2(64);
  l_any      BOOLEAN := FALSE;

  CURSOR c_repo IS
    SELECT tablespace_name,
           REGR_SLOPE(used_gb,  snap_day - TRUNC(SYSDATE - &history_days)) AS slope,
           REGR_INTERCEPT(used_gb, snap_day - TRUNC(SYSDATE - &history_days)) AS intercept,
           ROUND(REGR_R2(used_gb, snap_day - TRUNC(SYSDATE - &history_days)),3) AS r2,
           MAX(used_gb) KEEP (DENSE_RANK LAST ORDER BY snap_day) AS latest_used_gb,
           MAX(max_gb)  KEEP (DENSE_RANK LAST ORDER BY snap_day) AS ceiling_gb,
           COUNT(*) AS pts
    FROM   cpr_space_snapshot
    WHERE  snap_day > TRUNC(SYSDATE) - &history_days
    GROUP  BY tablespace_name
    HAVING COUNT(*) >= &min_points;

  PROCEDURE emit(p_ts VARCHAR2, p_slope NUMBER, p_latest NUMBER,
                 p_ceiling NUMBER, p_r2 NUMBER, p_pts NUMBER) IS
    l_proj    NUMBER;
    l_to_full NUMBER;
  BEGIN
    l_proj := ROUND(p_latest + NVL(p_slope,0) * &horizon_days, 2);
    IF p_slope IS NULL OR p_slope <= 0 OR p_ceiling IS NULL OR p_ceiling <= p_latest THEN
      l_to_full := NULL;  -- not growing, or already at/over ceiling
    ELSE
      l_to_full := ROUND((p_ceiling - p_latest) / p_slope, 0);
    END IF;

    DBMS_OUTPUT.PUT_LINE(
      RPAD(p_ts,30) ||
      'slope_gb_day=' || RPAD(NVL(TO_CHAR(ROUND(p_slope,4)),'n/a'),12) ||
      'r2=' || RPAD(NVL(TO_CHAR(p_r2),'n/a'),7) ||
      'latest_gb=' || RPAD(TO_CHAR(p_latest),10) ||
      'proj_' || &horizon_days || 'd_gb=' || RPAD(TO_CHAR(l_proj),10) ||
      'days_to_full=' || NVL(TO_CHAR(l_to_full),'>horizon/none') ||
      '  pts=' || p_pts);

    DBMS_OUTPUT.PUT_LINE('KEYVAL fc_' || p_ts || '_slope_gb_day=' || NVL(TO_CHAR(ROUND(p_slope,4)),'0'));
    DBMS_OUTPUT.PUT_LINE('KEYVAL fc_' || p_ts || '_proj_gb=' || TO_CHAR(l_proj));
    IF l_to_full IS NOT NULL THEN
      DBMS_OUTPUT.PUT_LINE('KEYVAL fc_' || p_ts || '_days_to_full=' || TO_CHAR(l_to_full));
    END IF;
  END emit;

BEGIN
  SELECT COUNT(*) INTO l_has_repo
  FROM   all_tables
  WHERE  table_name = 'CPR_SPACE_SNAPSHOT'
    AND  owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA');

  DBMS_OUTPUT.PUT_LINE('=== Growth forecast (OLS) — history ' || &history_days ||
                       'd, horizon ' || &horizon_days || 'd, min ' || &min_points || ' points ===');

  IF l_has_repo > 0 THEN
    l_src := 'CPR_SPACE_SNAPSHOT';
    DBMS_OUTPUT.PUT_LINE('-- source: ' || l_src);
    FOR r IN c_repo LOOP
      l_any := TRUE;
      emit(r.tablespace_name, r.slope, r.latest_used_gb, r.ceiling_gb, r.r2, r.pts);
    END LOOP;
  ELSE
    l_src := 'DBA_HIST_TBSPC_SPACE_USAGE';
    DBMS_OUTPUT.PUT_LINE('-- source: ' || l_src || ' (AWR fallback; Diagnostics Pack)');
    DBMS_OUTPUT.PUT_LINE('-- CPR_SPACE_SNAPSHOT not found — enable long-term capture via runbook #metrics-repo for better forecasts.');
    BEGIN
      FOR r IN (
        SELECT ts.name AS tablespace_name,
               REGR_SLOPE(used_gb, dday) AS slope,
               ROUND(REGR_R2(used_gb, dday),3) AS r2,
               MAX(used_gb) KEEP (DENSE_RANK LAST ORDER BY dday) AS latest_used_gb,
               MAX(ceiling_gb) KEEP (DENSE_RANK LAST ORDER BY dday) AS ceiling_gb,
               COUNT(*) AS pts
        FROM (
          SELECT h.tablespace_id,
                 TRUNC(CAST(sn.end_interval_time AS DATE)) - TRUNC(SYSDATE - &history_days) AS dday,
                 MAX(h.tablespace_usedsize * dt.block_size / 1073741824) AS used_gb,
                 MAX(h.tablespace_maxsize  * dt.block_size / 1073741824) AS ceiling_gb
          FROM   dba_hist_tbspc_space_usage h
          JOIN   dba_hist_snapshot sn ON sn.snap_id = h.snap_id AND sn.dbid = h.dbid
          JOIN   v$tablespace ts2     ON ts2.ts# = h.tablespace_id
          JOIN   dba_tablespaces dt   ON dt.tablespace_name = ts2.name
          WHERE  sn.end_interval_time > SYSTIMESTAMP - NUMTODSINTERVAL(&history_days,'DAY')
          GROUP  BY h.tablespace_id, TRUNC(CAST(sn.end_interval_time AS DATE))
        ) s
        JOIN v$tablespace ts ON ts.ts# = s.tablespace_id
        GROUP  BY ts.name
        HAVING COUNT(*) >= &min_points
      ) LOOP
        l_any := TRUE;
        emit(r.tablespace_name, r.slope, r.latest_used_gb, r.ceiling_gb, r.r2, r.pts);
      END LOOP;
    EXCEPTION WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('-- AWR history unavailable (rc=' || SQLCODE || '). No forecast produced.');
    END;
  END IF;

  IF NOT l_any THEN
    DBMS_OUTPUT.PUT_LINE('-- Not enough history points yet (need >= ' || &min_points ||
                         '). Keep the daily capture running.');
    DBMS_OUTPUT.PUT_LINE('KEYVAL forecast_tablespaces=0');
  END IF;
  DBMS_OUTPUT.PUT_LINE('KEYVAL forecast_source=' || l_src);
END;
/

PROMPT === growth_forecast.sql complete ===
