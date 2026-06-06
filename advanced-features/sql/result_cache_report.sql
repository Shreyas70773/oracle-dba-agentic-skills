-- result_cache_report.sql
-- TIER: T1 | OBSERVE | read-only Result Cache configuration + hit/miss statistics
-- Run via SQLcl saved connection dba_ai_conn:  @result_cache_report.sql
-- No DML/DDL. Uses DBMS_RESULT_CACHE.MEMORY_REPORT + V$RESULT_CACHE_STATISTICS.
-- Runs on Oracle 19c and 23ai, EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE

PROMPT === Result cache parameters ===
COLUMN name  FORMAT A30
COLUMN value FORMAT A40
SELECT name, value
FROM   v$parameter
WHERE  name IN ('result_cache_mode','result_cache_max_size',
                'result_cache_max_result','result_cache_remote_expiration',
                'client_result_cache_size','client_result_cache_lag')
ORDER  BY name;

PROMPT
PROMPT === Result cache status (DBMS_RESULT_CACHE.STATUS) ===
SET HEADING OFF
SELECT 'KEYVAL result_cache_status=' || DBMS_RESULT_CACHE.STATUS FROM dual;
SET HEADING ON

PROMPT
PROMPT === Result cache statistics (V$RESULT_CACHE_STATISTICS) ===
COLUMN name  FORMAT A40
COLUMN value FORMAT A24
SELECT name, value FROM v$result_cache_statistics ORDER BY id;

PROMPT
PROMPT === Memory report (DBMS_RESULT_CACHE.MEMORY_REPORT) ===
SET SERVEROUTPUT ON
BEGIN
  DBMS_RESULT_CACHE.MEMORY_REPORT(detailed => FALSE);
END;
/

PROMPT
PROMPT === KEYVAL summary ===
SET HEADING OFF
SELECT 'KEYVAL ' || REPLACE(LOWER(name),' ','_') || '=' || value
FROM   v$result_cache_statistics
WHERE  name IN ('Create Count Success','Find Count','Invalidation Count',
                'Block Count Maximum','Block Count Current');
SET HEADING ON

PROMPT === result_cache_report.sql complete ===
