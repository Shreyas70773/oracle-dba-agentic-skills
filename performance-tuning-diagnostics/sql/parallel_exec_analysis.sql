-- parallel_exec_analysis.sql
-- TIER: T1 | OBSERVE | read-only parallel execution (PX) health & efficiency report
-- Run via SQLcl saved connection dba_ai_conn:  @parallel_exec_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reads V$PX_*, V$PQ_*, GV$ and DBA_HIST where available.
--
-- Purpose: show how parallel query is configured and behaving — downgrades,
-- serialized statements, PX server pool pressure, skew across slaves, and which
-- objects/SQL drive PX. CHANGING parallel parameters (parallel_degree_policy,
-- parallel_max_servers, table DEGREE, Auto DOP) is TIER 3 (workload-wide blast
-- radius) -> references/runbooks.md#parallel-exec-tuning. This script ONLY observes.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Parallel configuration parameters (V$PARAMETER) ===
COLUMN name  FORMAT A36
COLUMN value FORMAT A30
SELECT name, value
FROM   v$parameter
WHERE  name IN ('parallel_degree_policy','parallel_min_servers','parallel_max_servers',
                'parallel_servers_target','parallel_degree_limit','parallel_min_time_threshold',
                'parallel_force_local','parallel_threads_per_cpu','cpu_count',
                'parallel_adaptive_multi_user','parallel_min_percent',
                'parallel_execution_message_size','parallel_degree_level')
ORDER  BY name;

PROMPT
PROMPT === PX server pool utilization now (V$PX_PROCESS_SYSSTAT) ===
COLUMN statistic FORMAT A36
COLUMN value     FORMAT A24
SELECT statistic, value
FROM   v$px_process_sysstat
WHERE  statistic IN ('Servers In Use','Servers Available','Servers Started',
                     'Servers Shutdown','Servers Highwater','Servers Cleaned Up',
                     'Server Sessions','Memory Chunks Allocated')
ORDER  BY statistic;

PROMPT
PROMPT === Parallel statement downgrades since startup (V$SYSSTAT) ===
PROMPT === 'downgraded to serial' / 'downgraded *' => DOP requested but not granted ===
COLUMN name  FORMAT A52
COLUMN value FORMAT 999,999,999,990
SELECT name, value
FROM   v$sysstat
WHERE  name LIKE 'Parallel operations%'
   OR  name LIKE 'queries parallelized%'
   OR  name LIKE 'DML statements parallelized%'
   OR  name LIKE 'DDL statements parallelized%'
ORDER  BY name;

PROMPT
PROMPT === Parallel sessions running right now (GV$PX_SESSION joined to GV$SESSION) ===
COLUMN qcsid       FORMAT 999990 HEADING 'QC_SID'
COLUMN degree      FORMAT 99990 HEADING 'DOP'
COLUMN req_degree  FORMAT 99990 HEADING 'REQ_DOP'
COLUMN slaves      FORMAT 99990
COLUMN sql_id      FORMAT A16
COLUMN username    FORMAT A18
SELECT px.qcsid,
       px.degree,
       px.req_degree,
       COUNT(*)              AS slaves,
       MAX(s.sql_id)         AS sql_id,
       MAX(s.username)       AS username
FROM   gv$px_session px
       JOIN gv$session s ON s.inst_id = px.inst_id AND s.sid = px.sid
WHERE  px.qcsid IS NOT NULL
GROUP  BY px.qcsid, px.degree, px.req_degree
ORDER  BY slaves DESC;

PROMPT
PROMPT === Per-slave work skew for active PX sets (V$PX_SESSTAT 'Queries Parallelized') ===
PROMPT === Large variance in rows/bytes across slaves => data/partition skew ===
COLUMN qcsid   FORMAT 999990 HEADING 'QC_SID'
COLUMN server# FORMAT 99990 HEADING 'SVR#'
COLUMN statistic FORMAT A24
COLUMN value   FORMAT 999,999,999,990
SELECT * FROM (
  SELECT st.qcsid, st.server_set, st.server#, n.name AS statistic, st.value
  FROM   v$px_sesstat st
         JOIN v$statname n ON n.statistic# = st.statistic#
  WHERE  n.name IN ('physical reads','consistent gets','rows processed','bytes sent via SQL*Net to client')
    AND  st.server# IS NOT NULL
  ORDER  BY st.qcsid, st.server_set, st.value DESC
) WHERE ROWNUM <= 60;

PROMPT
PROMPT === Objects with a non-default parallel DEGREE set (DBA_TABLES / DBA_INDEXES) ===
COLUMN owner       FORMAT A20
COLUMN object_name FORMAT A30
COLUMN object_type FORMAT A8
COLUMN degree      FORMAT A10
SELECT owner, table_name AS object_name, 'TABLE' AS object_type, TRIM(degree) AS degree
FROM   dba_tables
WHERE  TRIM(degree) NOT IN ('1','0','DEFAULT')
  AND  owner NOT IN ('SYS','SYSTEM','AUDSYS','DBSNMP','OUTLN','GSMADMIN_INTERNAL')
UNION ALL
SELECT owner, index_name, 'INDEX', TRIM(degree)
FROM   dba_indexes
WHERE  TRIM(degree) NOT IN ('1','0','DEFAULT')
  AND  owner NOT IN ('SYS','SYSTEM','AUDSYS','DBSNMP','OUTLN','GSMADMIN_INTERNAL')
ORDER  BY 1,2
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === Top recent PX SQL by px_servers_executions (V$SQL) ===
COLUMN sql_id          FORMAT A16
COLUMN px_servers_exec FORMAT 999,999,990 HEADING 'PX_SVR_EXEC'
COLUMN executions      FORMAT 999,999,990
COLUMN elapsed_s       FORMAT 999,999,990.9
COLUMN sql_text        FORMAT A60
SELECT * FROM (
  SELECT sql_id,
         px_servers_executions AS px_servers_exec,
         executions,
         ROUND(elapsed_time/1e6,1) AS elapsed_s,
         SUBSTR(sql_text,1,60)     AS sql_text
  FROM   v$sql
  WHERE  px_servers_executions > 0
  ORDER  BY px_servers_executions DESC
) WHERE ROWNUM <= 25;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL px_downgrade_to_serial=' ||
       NVL(TO_CHAR(MAX(DECODE(name,'Parallel operations downgraded to serial',value))),'0') ||
       ' px_downgraded_75plus=' ||
       NVL(TO_CHAR(MAX(DECODE(name,'Parallel operations downgraded 75 to 99 pct',value))),'0')
FROM   v$sysstat WHERE name LIKE 'Parallel operations%';
SELECT 'KEYVAL px_servers_in_use=' ||
       NVL(MAX(DECODE(statistic,'Servers In Use',value)),'0') ||
       ' px_servers_highwater=' ||
       NVL(MAX(DECODE(statistic,'Servers Highwater',value)),'0')
FROM   v$px_process_sysstat;
SET HEADING ON

PROMPT === parallel_exec_analysis.sql complete ===
