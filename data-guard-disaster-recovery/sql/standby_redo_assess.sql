-- standby_redo_assess.sql
-- TIER: T1 | OBSERVE | read-only assessment of Standby Redo Log (SRL) configuration
-- Run via SQLcl saved connection dba_ai_conn:  @standby_redo_assess.sql
-- Runs on Oracle 19c and 23ai, EE, Data Guard topology. No DML/DDL. No secrets.
--
-- Used by standby_redo_management.{sh,ps1} (T2) to decide whether SRLs are
-- correctly sized and counted. The DG best-practice rule it checks:
--   required SRL groups per thread = (online redo log groups per thread) + 1
--   and every SRL member size must EXACTLY match the largest online redo log.
-- Emits KEYVAL lines the wrapper parses to decide add / noop.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Role + thread layout — V$DATABASE / V$THREAD ===
COLUMN db_unique_name FORMAT A20
COLUMN database_role  FORMAT A18
SELECT db_unique_name, database_role FROM v$database;

PROMPT
PROMPT === Online redo logs (current) — V$LOG ===
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN groups    FORMAT 9990
COLUMN bytes_mb  FORMAT 99999990 HEADING 'SIZE_MB'
SELECT thread#                  AS thread_no,
       COUNT(*)                 AS groups,
       MAX(bytes)/1024/1024     AS bytes_mb
FROM   v$log
GROUP  BY thread#
ORDER  BY thread#;

PROMPT
PROMPT === Standby redo logs (current) — V$STANDBY_LOG ===
COLUMN thread_no FORMAT 9990 HEADING 'THR'
COLUMN srl_groups FORMAT 9990
COLUMN bytes_mb   FORMAT 99999990 HEADING 'SIZE_MB'
COLUMN status     FORMAT A12
SELECT thread#              AS thread_no,
       COUNT(*)             AS srl_groups,
       MAX(bytes)/1024/1024 AS bytes_mb,
       MAX(status)          AS status
FROM   v$standby_log
GROUP  BY thread#
ORDER  BY thread#;

PROMPT
PROMPT === SRL members (files) — V$STANDBY_LOG + V$LOGFILE (TYPE=STANDBY) ===
COLUMN group_no FORMAT 9990 HEADING 'GRP#'
COLUMN member   FORMAT A70
COLUMN type     FORMAT A10
SELECT lf.group#  AS group_no,
       lf.member  AS member,
       lf.type    AS type
FROM   v$logfile lf
WHERE  lf.type = 'STANDBY'
ORDER  BY lf.group#;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL database_role=' || database_role FROM v$database;
-- threads in use
SELECT 'KEYVAL threads=' || TO_CHAR(COUNT(DISTINCT thread#)) FROM v$log;
-- per-thread online group count (max across threads) and SRL group count
SELECT 'KEYVAL online_groups_per_thread=' ||
       TO_CHAR(MAX(g)) FROM (SELECT thread#, COUNT(*) g FROM v$log GROUP BY thread#);
SELECT 'KEYVAL srl_groups_per_thread=' ||
       NVL(TO_CHAR(MAX(g)),'0') FROM (SELECT thread#, COUNT(*) g FROM v$standby_log GROUP BY thread#);
-- recommended SRL groups per thread = online groups per thread + 1
SELECT 'KEYVAL recommended_srl_per_thread=' ||
       TO_CHAR(MAX(g) + 1) FROM (SELECT thread#, COUNT(*) g FROM v$log GROUP BY thread#);
-- largest online redo log size in MB (SRLs must match this exactly)
SELECT 'KEYVAL online_max_mb=' ||
       TO_CHAR(MAX(bytes)/1024/1024) FROM v$log;
SELECT 'KEYVAL srl_max_mb=' ||
       NVL(TO_CHAR(MAX(bytes)/1024/1024),'0') FROM v$standby_log;
-- do existing SRLs match the largest online log size?
SELECT 'KEYVAL srl_size_mismatch=' ||
       CASE WHEN (SELECT NVL(MAX(bytes),0) FROM v$standby_log) > 0
                 AND (SELECT MAX(bytes) FROM v$standby_log) <> (SELECT MAX(bytes) FROM v$log)
            THEN 'YES' ELSE 'NO' END
FROM   dual;
-- how many SRL groups still need adding (per thread, simple model)
SELECT 'KEYVAL srl_groups_needed=' ||
       TO_CHAR(GREATEST(0,
         ((SELECT MAX(g) FROM (SELECT thread#, COUNT(*) g FROM v$log GROUP BY thread#)) + 1)
         - NVL((SELECT MAX(g) FROM (SELECT thread#, COUNT(*) g FROM v$standby_log GROUP BY thread#)),0)))
FROM   dual;
SET HEADING ON

PROMPT === standby_redo_assess.sql complete ===
