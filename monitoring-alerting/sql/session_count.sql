-- session_count.sql
-- TIER: T1 | OBSERVE | read-only session / connection count report
-- Run via SQLcl saved connection dba_ai_conn:  @session_count.sql
-- Covers L1 task: "Session / connection count monitoring".
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits KEYVAL lines for alerting.
--
-- Two things to watch: (1) approaching the PROCESSES / SESSIONS init limits
-- (ORA-00018 "maximum number of sessions exceeded" / ORA-00020 "maximum number of
-- processes exceeded" stall new logins); (2) abnormal totals, blocked/sniped
-- counts, or a single user/host/program hogging sessions.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Resource limits vs current usage — V$RESOURCE_LIMIT ===
COLUMN resource_name   FORMAT A24
COLUMN current_utilization FORMAT 9999990
COLUMN max_utilization     FORMAT 9999990
COLUMN limit_value         FORMAT A14
COLUMN pct_of_limit        FORMAT 9990.99
SELECT resource_name                                            AS resource_name,
       current_utilization                                      AS current_utilization,
       max_utilization                                          AS max_utilization,
       limit_value                                              AS limit_value,
       CASE WHEN limit_value NOT IN ('UNLIMITED', ' UNLIMITED')
                 AND TO_NUMBER(NULLIF(TRIM(limit_value), 'UNLIMITED')) > 0
            THEN ROUND(100 * current_utilization /
                       TO_NUMBER(TRIM(limit_value)), 2)
            ELSE NULL END                                       AS pct_of_limit
FROM   v$resource_limit
WHERE  resource_name IN ('processes', 'sessions', 'transactions', 'enqueue_locks')
ORDER  BY resource_name;

PROMPT
PROMPT === Sessions by status / type — V$SESSION ===
COLUMN status FORMAT A12
COLUMN type   FORMAT A12
COLUMN cnt    FORMAT 9999990
SELECT status                                                   AS status,
       type                                                     AS type,
       COUNT(*)                                                 AS cnt
FROM   v$session
GROUP  BY status, type
ORDER  BY cnt DESC;

PROMPT
PROMPT === Top 15 sessions by (username, machine, program) — V$SESSION ===
COLUMN username FORMAT A24
COLUMN machine  FORMAT A30
COLUMN program  FORMAT A30
COLUMN cnt      FORMAT 9999990
SELECT NVL(username, '(background)')                            AS username,
       machine                                                  AS machine,
       program                                                  AS program,
       COUNT(*)                                                 AS cnt
FROM   v$session
GROUP  BY username, machine, program
ORDER  BY cnt DESC
FETCH FIRST 15 ROWS ONLY;

PROMPT
PROMPT === KEYVAL summary (machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL sessions_total=' || TO_CHAR(COUNT(*)) FROM v$session;
SELECT 'KEYVAL sessions_active=' || TO_CHAR(COUNT(*)) FROM v$session WHERE status = 'ACTIVE';
SELECT 'KEYVAL sessions_blocked=' || TO_CHAR(COUNT(*)) FROM v$session WHERE blocking_session IS NOT NULL;
SELECT 'KEYVAL processes_pct_of_limit=' ||
       NVL(TO_CHAR(ROUND(100 * current_utilization /
            NULLIF(TO_NUMBER(NULLIF(TRIM(limit_value), 'UNLIMITED')), 0), 2)), '0')
FROM   v$resource_limit WHERE resource_name = 'processes';
SELECT 'KEYVAL sessions_pct_of_limit=' ||
       NVL(TO_CHAR(ROUND(100 * current_utilization /
            NULLIF(TO_NUMBER(NULLIF(TRIM(limit_value), 'UNLIMITED')), 0), 2)), '0')
FROM   v$resource_limit WHERE resource_name = 'sessions';
SET HEADING ON

PROMPT === session_count.sql complete ===
