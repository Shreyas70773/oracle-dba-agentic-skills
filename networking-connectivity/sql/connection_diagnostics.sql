-- TIER: T1 | OBSERVE | in-DB side of ORA-12xxx connection-error diagnosis (read-only)
-- Run via: connect_db networking conn-diag "@sql/connection_diagnostics.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn)
--
-- The fact that THIS script runs at all already proves dba_ai_conn can reach the
-- DB. It then surfaces the in-database facts that explain the most common client
-- ORA-12xxx connection failures, so the host-side diagnose script can correlate:
--
--   ORA-12514  listener does not know the requested SERVICE   -> service_names / registration
--   ORA-12505  listener does not know the requested SID       -> instance_name / static SID
--   ORA-12516/ORA-12520  no handler / dedicated server unavailable -> processes/sessions at limit
--   ORA-12519  no appropriate service handler                -> service blocked / not READY
--   ORA-00018/ORA-00020  maximum sessions/processes exceeded  -> resource saturation
--   ORA-12537/ORA-12547  connection closed / lost contact     -> often resource/listener-side
--
-- Changes nothing. Stable across Oracle 19c and 23ai (EE, single_instance / Data Guard).

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 300
WHENEVER SQLERROR EXIT 1

PROMPT === Instance identity (compare to client SERVICE/SID in tnsnames/EZConnect) ===
COLUMN name FORMAT A22
COLUMN value FORMAT A100
SELECT name, value FROM v$parameter
WHERE  name IN ('service_names','instance_name','db_domain',
                'local_listener','remote_listener','dispatchers')
ORDER  BY name;

PROMPT
PROMPT === Instance status (must be OPEN to accept normal connections) ===
COLUMN instance_name FORMAT A20
COLUMN host_name     FORMAT A40
COLUMN status        FORMAT A12
COLUMN database_status FORMAT A16
SELECT instance_name, host_name, status, database_status, logins
FROM   v$instance;

PROMPT
PROMPT === Resource saturation (explains ORA-12516/12519/12520, ORA-00018/00020) ===
COLUMN resource_name FORMAT A20
SELECT resource_name, current_utilization, max_utilization, limit_value
FROM   v$resource_limit
WHERE  resource_name IN ('processes','sessions');

PROMPT
PROMPT === Services and whether they are accepting connections ===
COLUMN name FORMAT A40
COLUMN network_name FORMAT A40
COLUMN blocked FORMAT A8
SELECT name, network_name, blocked
FROM   v$active_services
ORDER  BY name;

PROMPT
PROMPT === Recent server-side TNS/connection errors in the alert pipeline ===
-- (Read-only sample of incident metadata; full text lives in the host alert log.)
COLUMN problem_key FORMAT A45
COLUMN last_incident FORMAT A30
SELECT problem_key,
       TO_CHAR(MAX(create_time),'YYYY-MM-DD HH24:MI:SS') AS last_incident,
       COUNT(*) AS occurrences
FROM   v$diag_problem
WHERE  problem_key LIKE 'ORA 12%'
    OR problem_key LIKE 'ORA 6%'
    OR problem_key LIKE '%TNS%'
GROUP  BY problem_key
ORDER  BY MAX(create_time) DESC
FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === Interpretation hints ===
PROMPT * Client ORA-12514 but service_names looks right here -> registration not
PROMPT   refreshed: run ALTER SYSTEM REGISTER (sql/force_service_registration.sql)
PROMPT   and check `lsnrctl status` shows the service READY (not UNKNOWN/absent).
PROMPT * processes/sessions near limit -> ORA-12516/12519/12520 / ORA-00018/00020;
PROMPT   shed load or raise limits (parameters domain), do not just retry.
PROMPT * STATUS not OPEN -> only restricted/SYSDBA logins succeed.
PROMPT === end of connection diagnostics ===
