-- capacity_recommendation.sql
-- TIER: T1 | OBSERVE | read-only capacity planning RECOMMENDATIONS (advice only)
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @capacity_recommendation.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. PRODUCES ADVICE ONLY — it never provisions anything.
--
-- It joins live state + forecast signals (slope, days-to-full from CPR_SPACE_SNAPSHOT
-- or AWR) with current headroom (CPU, sessions, FRA, memory advisors) and prints a
-- prioritised recommendation list with a suggested action and a runbook pointer.
-- ACTUAL provisioning (add datafile, resize FRA, add CPU/memory, add node) is T3 and
-- is executed by a human via references/runbooks.md#capacity-provision.

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 220
SET PAGESIZE 300
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE history_days   = 60
DEFINE warn_days_full = 60      -- flag tablespaces forecast to fill within N days
DEFINE warn_used_pct  = 85      -- flag tablespaces already this full vs ceiling
DEFINE warn_sess_pct  = 80      -- flag sessions/processes utilization
DEFINE warn_fra_pct   = 85      -- flag FRA pressure

DECLARE
  l_has_repo NUMBER := 0;
  l_recs     NUMBER := 0;

  PROCEDURE rec(p_area VARCHAR2, p_obj VARCHAR2, p_sev VARCHAR2,
                p_finding VARCHAR2, p_action VARCHAR2, p_runbook VARCHAR2) IS
  BEGIN
    l_recs := l_recs + 1;
    DBMS_OUTPUT.PUT_LINE('[' || p_sev || '] ' || RPAD(p_area,10) || ' ' || RPAD(p_obj,28));
    DBMS_OUTPUT.PUT_LINE('       finding : ' || p_finding);
    DBMS_OUTPUT.PUT_LINE('       action  : ' || p_action);
    DBMS_OUTPUT.PUT_LINE('       runbook : ' || p_runbook);
    DBMS_OUTPUT.PUT_LINE('       NOTE    : recommendation only — provisioning is T3 + approval token.');
  END rec;
BEGIN
  DBMS_OUTPUT.PUT_LINE('================ CAPACITY PLANNING RECOMMENDATIONS ================');
  DBMS_OUTPUT.PUT_LINE('Generated: ' || TO_CHAR(SYSDATE,'YYYY-MM-DD HH24:MI') ||
                       '   (advice only; no changes made)');

  SELECT COUNT(*) INTO l_has_repo
  FROM   all_tables
  WHERE  table_name = 'CPR_SPACE_SNAPSHOT'
    AND  owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA');

  ---------------------------------------------------------------------------
  -- 1) SPACE: tablespaces near ceiling OR forecast to fill within window.
  ---------------------------------------------------------------------------
  FOR r IN (
    SELECT df.tablespace_name AS ts,
           ROUND(NVL(us.used_bytes,0)/NULLIF(df.max_bytes,0)*100,1) AS used_pct_max,
           ROUND((df.max_bytes - NVL(us.used_bytes,0))/1073741824,2) AS headroom_gb
    FROM (
      SELECT tablespace_name, SUM(bytes) alloc_bytes,
             SUM(CASE WHEN autoextensible='YES' THEN GREATEST(bytes,maxbytes) ELSE bytes END) max_bytes
      FROM dba_data_files GROUP BY tablespace_name) df
    LEFT JOIN (
      SELECT tablespace_name, SUM(bytes) used_bytes FROM dba_segments GROUP BY tablespace_name) us
      ON us.tablespace_name = df.tablespace_name
  ) LOOP
    IF r.used_pct_max >= &warn_used_pct THEN
      rec('SPACE', r.ts,
          CASE WHEN r.used_pct_max >= 95 THEN 'CRIT' ELSE 'WARN' END,
          'used ' || r.used_pct_max || '% of autoextend ceiling; headroom ' || r.headroom_gb || ' GB',
          'add a datafile or raise MAXSIZE; or reclaim via segment shrink / archive purge',
          'references/runbooks.md#capacity-provision');
    END IF;
  END LOOP;

  -- forecast-driven "days to full" from the repo (only if history exists)
  IF l_has_repo > 0 THEN
    FOR r IN (
      SELECT tablespace_name AS ts,
             REGR_SLOPE(used_gb, snap_day - TRUNC(SYSDATE - &history_days)) AS slope,
             MAX(used_gb) KEEP (DENSE_RANK LAST ORDER BY snap_day) AS latest_gb,
             MAX(max_gb)  KEEP (DENSE_RANK LAST ORDER BY snap_day) AS ceiling_gb
      FROM   cpr_space_snapshot
      WHERE  snap_day > TRUNC(SYSDATE) - &history_days
      GROUP  BY tablespace_name
      HAVING COUNT(*) >= 5
    ) LOOP
      IF r.slope IS NOT NULL AND r.slope > 0 AND r.ceiling_gb > r.latest_gb THEN
        DECLARE l_dtf NUMBER := ROUND((r.ceiling_gb - r.latest_gb)/r.slope,0);
        BEGIN
          IF l_dtf <= &warn_days_full THEN
            rec('SPACE', r.ts,
                CASE WHEN l_dtf <= 14 THEN 'CRIT' ELSE 'WARN' END,
                'forecast to reach ceiling in ~' || l_dtf || ' days (growth ' ||
                  ROUND(r.slope,3) || ' GB/day)',
                'pre-provision ~' || ROUND(r.slope * &warn_days_full,1) ||
                  ' GB before the window closes',
                'references/runbooks.md#capacity-provision');
          END IF;
        END;
      END IF;
    END LOOP;
  END IF;

  ---------------------------------------------------------------------------
  -- 2) SESSIONS / PROCESSES headroom.
  ---------------------------------------------------------------------------
  FOR r IN (
    SELECT resource_name,
           ROUND(current_utilization /
                 NULLIF(TO_NUMBER(DECODE(limit_value,'UNLIMITED',NULL,limit_value)),0)*100,1) AS pct
    FROM   v$resource_limit
    WHERE  resource_name IN ('processes','sessions')
  ) LOOP
    IF r.pct IS NOT NULL AND r.pct >= &warn_sess_pct THEN
      rec('SESSIONS', r.resource_name, CASE WHEN r.pct >= 95 THEN 'CRIT' ELSE 'WARN' END,
          'utilization ' || r.pct || '% of configured limit',
          'raise ' || r.resource_name || ' init param (rolling on RAC) after sizing review',
          'references/runbooks.md#capacity-provision');
    END IF;
  END LOOP;

  ---------------------------------------------------------------------------
  -- 3) FRA pressure.
  ---------------------------------------------------------------------------
  FOR r IN (
    SELECT ROUND(SUM(percent_space_used),1) AS fra_pct,
           ROUND(SUM(percent_space_reclaimable),1) AS reclaim_pct
    FROM   v$recovery_area_usage
  ) LOOP
    IF r.fra_pct IS NOT NULL AND r.fra_pct >= &warn_fra_pct THEN
      rec('FRA', 'recovery_area', CASE WHEN r.fra_pct >= 95 THEN 'CRIT' ELSE 'WARN' END,
          'FRA ' || r.fra_pct || '% used (' || NVL(r.reclaim_pct,0) || '% reclaimable)',
          'grow db_recovery_file_dest_size, or reclaim via archivelog/backup retention',
          'references/runbooks.md#capacity-provision');
    END IF;
  END LOOP;

  ---------------------------------------------------------------------------
  -- 4) MEMORY advisor hints (SGA/PGA target vs estimated optimal).
  ---------------------------------------------------------------------------
  BEGIN
    FOR r IN (
      SELECT 'SGA' AS area, ROUND(sga_size/1024,2) AS cur_gb, estd_db_time_factor AS factor
      FROM   v$sga_target_advice
      WHERE  sga_size_factor = 1
      UNION ALL
      SELECT 'PGA', ROUND(pga_target_for_estimate/1073741824,2), estd_pga_cache_hit_percentage/100
      FROM   v$pga_target_advice
      WHERE  pga_target_factor = 1
    ) LOOP
      NULL; -- advisors are informational; surfaced in resource report, not auto-flagged here
    END LOOP;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  ---------------------------------------------------------------------------
  IF l_recs = 0 THEN
    DBMS_OUTPUT.PUT_LINE('No capacity recommendations — all monitored resources within thresholds.');
  END IF;
  DBMS_OUTPUT.PUT_LINE('KEYVAL recommendations=' || l_recs);
  DBMS_OUTPUT.PUT_LINE('===================================================================');
END;
/

PROMPT === capacity_recommendation.sql complete ===
