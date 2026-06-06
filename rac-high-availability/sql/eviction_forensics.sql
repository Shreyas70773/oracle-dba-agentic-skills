-- eviction_forensics.sql
-- TIER: T1 | OBSERVE | read-only IN-DB forensic evidence for split-brain / node eviction RCA
-- Run via SQLcl saved connection dba_ai_conn:  @eviction_forensics.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (RAC).
-- No DML/DDL. No secrets.
--
-- This collects only the IN-DB side of the timeline. The decisive evidence for an
-- eviction RCA lives in OS/GI logs (ocssd.log, alert<host>.log, crsd.log, cssd
-- kernel messages, OS /var/log/messages) gathered by
-- scripts/eviction_evidence.{sh,ps1}. Correlate both by timestamp.
--
-- WHAT TO LOOK FOR:
--   * a reconfiguration / instance death recorded around the incident time
--   * which instance left, and whether others survived (who "won" the split-brain)
--   * LMON / LMS / LMD background-process trace activity near the event

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT OFF
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Current cluster membership (who is alive NOW) — GV$INSTANCE ===
COLUMN inst_id       FORMAT 9990
COLUMN instance_name FORMAT A18
COLUMN host_name     FORMAT A30
COLUMN status        FORMAT A10
COLUMN startup_time  FORMAT A20
SELECT inst_id, instance_name, host_name, status,
       TO_CHAR(startup_time,'YYYY-MM-DD HH24:MI:SS') AS startup_time
FROM   gv$instance
ORDER  BY inst_id;

PROMPT
PROMPT === Recent ALERT-log eviction/reconfig signatures (last 3 days) — V$DIAG_ALERT_EXT ===
PROMPT (Looks for the classic eviction / split-brain message text in the alert log.)
COLUMN originating_timestamp FORMAT A26
COLUMN message_text          FORMAT A120 WORD_WRAPPED
SELECT TO_CHAR(originating_timestamp,'YYYY-MM-DD HH24:MI:SS') AS originating_timestamp,
       message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '3' DAY
  AND  ( UPPER(message_text) LIKE '%RECONFIGURATION%'
      OR UPPER(message_text) LIKE '%EVICT%'
      OR UPPER(message_text) LIKE '%SPLIT BRAIN%'
      OR UPPER(message_text) LIKE '%LMON%'
      OR UPPER(message_text) LIKE '%INSTANCE % (NODE %)%'
      OR UPPER(message_text) LIKE '%REMOVED FROM CLUSTER%'
      OR UPPER(message_text) LIKE '%IPC SEND TIMEOUT%'
      OR UPPER(message_text) LIKE '%NETWORK HEARTBEAT%'
      OR UPPER(message_text) LIKE '%DISK HEARTBEAT%'
      OR UPPER(message_text) LIKE '%ORA-29740%'
      OR UPPER(message_text) LIKE '%ORA-481%'
      OR UPPER(message_text) LIKE '%TERMINATING THE INSTANCE%' )
ORDER  BY originating_timestamp DESC
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Background-process trace activity near the event — V$DIAG_ALERT_EXT (LM* / DIAG) ===
SELECT TO_CHAR(originating_timestamp,'YYYY-MM-DD HH24:MI:SS') AS originating_timestamp,
       component_id, message_text
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '3' DAY
  AND  ( message_text LIKE '%LMON%' OR message_text LIKE '%LMD%'
      OR message_text LIKE '%LMS%'  OR message_text LIKE '%LMHB%'
      OR message_text LIKE '%CKPT%' OR message_text LIKE '%DIAG%' )
ORDER  BY originating_timestamp DESC
FETCH FIRST 60 ROWS ONLY;

PROMPT
PROMPT === Reconfiguration evidence in GES/GCS — GV$GES_STATISTICS (reconfig counters) ===
COLUMN inst_id   FORMAT 9990
COLUMN statistic FORMAT A48
COLUMN value     FORMAT 999999999990
SELECT inst_id, name AS statistic, value
FROM   gv$ges_statistics
WHERE  LOWER(name) LIKE '%reconfig%'
   OR  LOWER(name) LIKE '%dynamic remaster%'
ORDER  BY inst_id, name;

PROMPT
PROMPT === Instance recovery / SMON activity (a survivor recovering an evicted node) — GV$INSTANCE_RECOVERY ===
COLUMN inst_id FORMAT 9990
SELECT inst_id, recovery_estimated_ios, actual_redo_blks, target_redo_blks,
       estimated_mttr, target_mttr
FROM   gv$instance_recovery
ORDER  BY inst_id;

PROMPT
PROMPT === Summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL alive_instances=' || TO_CHAR(COUNT(*)) FROM gv$instance WHERE status='OPEN';
SELECT 'KEYVAL eviction_alert_hits_3d=' || TO_CHAR(COUNT(*))
FROM   v$diag_alert_ext
WHERE  originating_timestamp > SYSTIMESTAMP - INTERVAL '3' DAY
  AND  ( UPPER(message_text) LIKE '%EVICT%'
      OR UPPER(message_text) LIKE '%RECONFIGURATION%'
      OR UPPER(message_text) LIKE '%ORA-29740%' );
SELECT 'KEYVAL latest_startup=' ||
       NVL(TO_CHAR(MAX(startup_time),'YYYY-MM-DD HH24:MI:SS'),'NULL') FROM gv$instance;
SET HEADING ON

PROMPT === eviction_forensics.sql complete ===
PROMPT NOTE: Correlate these timestamps with ocssd.log / crsd.log / OS messages
PROMPT       collected by scripts/eviction_evidence.{sh,ps1}. The OS clusterware
PROMPT       logs are AUTHORITATIVE for the eviction decision; the DB only reacts.
