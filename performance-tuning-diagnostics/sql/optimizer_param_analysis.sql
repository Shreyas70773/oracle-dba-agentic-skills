-- optimizer_param_analysis.sql
-- TIER: T1 | OBSERVE | read-only optimizer parameter & environment audit
-- Run via SQLcl saved connection dba_ai_conn:  @optimizer_param_analysis.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Reports the optimizer's configured + session environment.
--
-- Purpose: show every optimizer-affecting parameter (system + any session-level
-- overrides), non-default values, fix_control / optimizer feature settings, and
-- system statistics. CHANGING any of these is TIER 3 (instance/plan-wide blast
-- radius) -> references/runbooks.md#optimizer-param-tuning. This script ONLY audits.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 300
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  CONTINUE

PROMPT === Headline optimizer parameters (V$PARAMETER) ===
COLUMN name        FORMAT A34
COLUMN value       FORMAT A28
COLUMN isdefault   FORMAT A9
COLUMN ismodified  FORMAT A12
SELECT name, value, isdefault, ismodified
FROM   v$parameter
WHERE  name IN ('optimizer_mode','optimizer_features_enable',
                'optimizer_index_cost_adj','optimizer_index_caching',
                'optimizer_dynamic_sampling','optimizer_adaptive_plans',
                'optimizer_adaptive_statistics','optimizer_use_invisible_indexes',
                'optimizer_use_sql_plan_baselines','optimizer_capture_sql_plan_baselines',
                'optimizer_inmemory_aware','optimizer_real_time_statistics',
                'db_file_multiblock_read_count','parallel_degree_policy',
                'cursor_sharing','result_cache_mode','star_transformation_enabled',
                'optimizer_use_pending_statistics')
ORDER  BY name;

PROMPT
PROMPT === ALL non-default modified parameters (V$PARAMETER WHERE isdefault='FALSE') ===
PROMPT === Anything here is a deliberate (or accidental) deviation worth justifying. ===
COLUMN name  FORMAT A40
COLUMN value FORMAT A60
SELECT name, value
FROM   v$parameter
WHERE  isdefault = 'FALSE'
  AND  isdeprecated = 'FALSE'
ORDER  BY name;

PROMPT
PROMPT === Underscore (_) optimizer params set away from default — RED FLAG, justify each ===
COLUMN name  FORMAT A44
COLUMN value FORMAT A40
SELECT i.ksppinm AS name, sv.ksppstvl AS value
FROM   sys.x$ksppi i
       JOIN sys.x$ksppsv sv ON i.indx = sv.indx
WHERE  i.ksppinm LIKE '\_optim%' ESCAPE '\'
  AND  sv.ksppstdf = 'FALSE'                 -- not at default
ORDER  BY i.ksppinm;

PROMPT
PROMPT === Session-level optimizer environment differing from instance (V$SES_OPTIMIZER_ENV) ===
COLUMN sid       FORMAT 999990
COLUMN name      FORMAT A40
COLUMN value     FORMAT A30
COLUMN isdefault FORMAT A9
SELECT * FROM (
  SELECT sid, name, value, isdefault
  FROM   v$ses_optimizer_env
  WHERE  isdefault = 'NO'
  ORDER  BY sid, name
) WHERE ROWNUM <= 50;

PROMPT
PROMPT === System (CPU/IO) statistics used by the CBO (SYS.AUX_STATS$) ===
COLUMN sname  FORMAT A18
COLUMN pname  FORMAT A16
COLUMN pval1  FORMAT 999,999,990.999
COLUMN pval2  FORMAT A24
SELECT sname, pname, pval1, pval2
FROM   sys.aux_stats$
ORDER  BY sname, pname;

PROMPT
PROMPT === Active optimizer fix_controls turned OFF from default (V$SYSTEM_FIX_CONTROL) ===
COLUMN bugno       FORMAT 9999999990
COLUMN value       FORMAT A6
COLUMN description FORMAT A60
COLUMN optimizer_feature_enable FORMAT A14 HEADING 'OFE'
SELECT bugno, value, optimizer_feature_enable, SUBSTR(description,1,60) AS description
FROM   v$system_fix_control
WHERE  value <> default_value
ORDER  BY bugno;

PROMPT
PROMPT === Automatic statistics / adaptive prefs (DBMS_STATS global prefs) ===
COLUMN pref  FORMAT A30
COLUMN val   FORMAT A40
SELECT 'AUTOSTATS_TARGET'        AS pref, DBMS_STATS.GET_PREFS('AUTOSTATS_TARGET')        AS val FROM dual UNION ALL
SELECT 'DEGREE',                        DBMS_STATS.GET_PREFS('DEGREE')                          FROM dual UNION ALL
SELECT 'ESTIMATE_PERCENT',              DBMS_STATS.GET_PREFS('ESTIMATE_PERCENT')                FROM dual UNION ALL
SELECT 'METHOD_OPT',                    DBMS_STATS.GET_PREFS('METHOD_OPT')                      FROM dual UNION ALL
SELECT 'INCREMENTAL',                   DBMS_STATS.GET_PREFS('INCREMENTAL')                     FROM dual UNION ALL
SELECT 'CASCADE',                       DBMS_STATS.GET_PREFS('CASCADE')                         FROM dual;

PROMPT
PROMPT === Machine-parseable summary (KEYVAL lines) ===
SET HEADING OFF
SELECT 'KEYVAL optimizer_features_enable=' || value
FROM   v$parameter WHERE name = 'optimizer_features_enable';
SELECT 'KEYVAL nondefault_param_count=' || TO_CHAR(COUNT(*))
FROM   v$parameter WHERE isdefault = 'FALSE' AND isdeprecated = 'FALSE';
SELECT 'KEYVAL underscore_optim_param_count=' || TO_CHAR(COUNT(*))
FROM   sys.x$ksppi i JOIN sys.x$ksppsv sv ON i.indx = sv.indx
WHERE  i.ksppinm LIKE '\_optim%' ESCAPE '\' AND sv.ksppstdf = 'FALSE';
SET HEADING ON

PROMPT === optimizer_param_analysis.sql complete ===
-- NOTE: x$ksppi / aux_stats$ require the dba_ai_conn user to have SELECT on those
-- fixed/internal objects (granted out of band per least-privilege site policy).
-- If not granted, those blocks return no rows / ORA-00942 and are skipped (CONTINUE).
