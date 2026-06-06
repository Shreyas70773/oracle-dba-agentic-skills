-- resource_utilization_report.sql
-- TIER: T1 | OBSERVE | read-only resource utilization report (CPU / memory / IO / sessions)
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @resource_utilization_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- AWR sections (DBA_HIST_*) need the Diagnostics Pack. They are wrapped so the
-- report degrades gracefully (V$ live metrics still print) if AWR is unlicensed.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE awr_hours = 24

PROMPT === Live system load — V$OSSTAT / V$SYSMETRIC ===
COLUMN metric_name FORMAT A40
COLUMN value       FORMAT 99999990.99
COLUMN unit        FORMAT A20
SELECT metric_name, ROUND(value, 2) AS value, metric_unit AS unit
FROM   v$sysmetric
WHERE  group_id = 2   -- System Metrics Long Duration
  AND  metric_name IN ('Host CPU Utilization (%)',
                       'Database CPU Time Ratio',
                       'Average Active Sessions',
                       'Database Wait Time Ratio',
                       'Logical Reads Per Sec',
                       'Physical Reads Per Sec',
                       'Physical Writes Per Sec',
                       'Executions Per Sec',
                       'User Transaction Per Sec',
                       'Current OS Load')
ORDER  BY metric_name;

PROMPT
PROMPT === Number of CPUs / cores (capacity denominator) — V$OSSTAT ===
COLUMN stat_name FORMAT A28
COLUMN value     FORMAT 99999990
SELECT stat_name, value
FROM   v$osstat
WHERE  stat_name IN ('NUM_CPUS','NUM_CPU_CORES','NUM_CPU_SOCKETS','PHYSICAL_MEMORY_BYTES');

PROMPT
PROMPT === SGA / PGA memory allocation — V$SGA / V$PGASTAT ===
COLUMN name      FORMAT A34
COLUMN size_gb   FORMAT 999990.99
SELECT name, ROUND(value/1073741824, 2) AS size_gb FROM v$sga
UNION ALL
SELECT 'PGA ' || name, ROUND(value/1073741824, 2)
FROM   v$pgastat
WHERE  name IN ('total PGA allocated','total PGA inuse','aggregate PGA target parameter');

PROMPT
PROMPT === Sessions vs limits (processes/sessions resource_limit) — V$RESOURCE_LIMIT ===
COLUMN resource_name FORMAT A24
COLUMN current_utilization FORMAT 9999990
COLUMN max_utilization     FORMAT 9999990
COLUMN limit_value         FORMAT A12
SELECT resource_name, current_utilization, max_utilization, limit_value
FROM   v$resource_limit
WHERE  resource_name IN ('processes','sessions','transactions','parallel_max_servers');

PROMPT
PROMPT === AWR trend: Average Active Sessions & Host CPU (last &awr_hours h) — DBA_HIST_SYSMETRIC_SUMMARY ===
SET HEADING OFF
DECLARE
  l_cnt NUMBER;
BEGIN
  BEGIN
    EXECUTE IMMEDIATE q'[
      SELECT COUNT(*) FROM dba_hist_sysmetric_summary
      WHERE  begin_time > SYSTIMESTAMP - NUMTODSINTERVAL(:h,'HOUR') AND ROWNUM = 1 ]'
      INTO l_cnt USING &awr_hours;
  EXCEPTION WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('-- AWR (DBA_HIST_*) unavailable or unlicensed (rc=' || SQLCODE ||
                         '); live V$ metrics above still valid.');
    l_cnt := 0;
  END;

  IF l_cnt > 0 THEN
    FOR r IN (
      SELECT metric_name,
             ROUND(AVG(average), 2) AS avg_val,
             ROUND(MAX(maxval), 2)  AS peak_val
      FROM   dba_hist_sysmetric_summary
      WHERE  begin_time > SYSTIMESTAMP - NUMTODSINTERVAL(&awr_hours,'HOUR')
        AND  metric_name IN ('Average Active Sessions','Host CPU Utilization (%)',
                             'Database CPU Time Ratio','Database Wait Time Ratio')
      GROUP  BY metric_name
      ORDER  BY metric_name
    ) LOOP
      DBMS_OUTPUT.PUT_LINE(RPAD(r.metric_name, 36) || 'avg=' || r.avg_val || ' peak=' || r.peak_val);
      DBMS_OUTPUT.PUT_LINE('KEYVAL awr_' ||
        REPLACE(REPLACE(REPLACE(LOWER(r.metric_name),' ','_'),'(',''),')','') ||
        '_avg=' || r.avg_val);
    END LOOP;
  END IF;
END;
/
SET HEADING ON

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL host_cpu_pct=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN metric_name='Host CPU Utilization (%)' THEN value END),2)),'NULL')
FROM   v$sysmetric WHERE group_id = 2;
SELECT 'KEYVAL avg_active_sessions=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN metric_name='Average Active Sessions' THEN value END),2)),'NULL')
FROM   v$sysmetric WHERE group_id = 2;
SELECT 'KEYVAL sessions_used_pct=' ||
       NVL(TO_CHAR(ROUND(MAX(CASE WHEN resource_name='sessions'
            THEN current_utilization / NULLIF(TO_NUMBER(DECODE(limit_value,'UNLIMITED',NULL,limit_value)),0) * 100 END),2)),'NULL')
FROM   v$resource_limit;
SET HEADING ON

PROMPT === resource_utilization_report.sql complete ===
