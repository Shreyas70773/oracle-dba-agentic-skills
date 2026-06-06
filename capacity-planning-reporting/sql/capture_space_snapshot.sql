-- capture_space_snapshot.sql
-- TIER: T2 | REVERSIBLE | INSERT one daily space snapshot row per tablespace
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @capture_space_snapshot.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- This is the ONLY mutating SQL in the skill and it is deliberately additive and
-- idempotent: it appends measurement rows to the skill's metrics repository table
-- CPR_SPACE_SNAPSHOT. It performs NO DDL. The table itself must already exist —
-- create it once via the T3 runbook references/runbooks.md#metrics-repo. If the
-- table is absent this script prints a NOTE and exits 0 (noop) WITHOUT erroring,
-- so a misconfigured environment never crashes the capture job.
--
-- Idempotency: a UNIQUE (snap_day, tablespace_name) constraint on the table (see
-- runbook) means re-running on the same calendar day MERGE-updates the day's row
-- instead of duplicating it.

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  l_exists NUMBER := 0;
  l_rows   NUMBER := 0;
BEGIN
  SELECT COUNT(*) INTO l_exists
  FROM   all_tables
  WHERE  table_name = 'CPR_SPACE_SNAPSHOT'
    AND  owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA');

  IF l_exists = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: CPR_SPACE_SNAPSHOT not found in current schema.');
    DBMS_OUTPUT.PUT_LINE('NOTE: create it once via runbook #metrics-repo, then re-run. Exiting noop.');
    DBMS_OUTPUT.PUT_LINE('KEYVAL snapshot_rows=0');
    DBMS_OUTPUT.PUT_LINE('KEYVAL snapshot_outcome=noop_no_repo');
    RETURN;
  END IF;

  -- MERGE one row per tablespace for today (idempotent on snap_day+tablespace_name).
  MERGE INTO cpr_space_snapshot tgt
  USING (
    SELECT df.tablespace_name                                          AS tablespace_name,
           ROUND(df.alloc_bytes / 1073741824, 4)                       AS alloc_gb,
           ROUND(NVL(us.used_bytes, 0) / 1073741824, 4)                AS used_gb,
           ROUND(df.max_bytes / 1073741824, 4)                         AS max_gb
    FROM (
           SELECT tablespace_name,
                  SUM(bytes) AS alloc_bytes,
                  SUM(CASE WHEN autoextensible='YES'
                           THEN GREATEST(bytes,maxbytes) ELSE bytes END) AS max_bytes
           FROM   dba_data_files GROUP BY tablespace_name
         ) df
    LEFT JOIN (
           SELECT tablespace_name, SUM(bytes) AS used_bytes
           FROM   dba_segments GROUP BY tablespace_name
         ) us ON us.tablespace_name = df.tablespace_name
  ) src
  ON (tgt.tablespace_name = src.tablespace_name AND tgt.snap_day = TRUNC(SYSDATE))
  WHEN MATCHED THEN UPDATE SET
        tgt.snap_time = SYSDATE,
        tgt.alloc_gb  = src.alloc_gb,
        tgt.used_gb   = src.used_gb,
        tgt.max_gb    = src.max_gb
  WHEN NOT MATCHED THEN INSERT
        (snap_id, snap_day, snap_time, tablespace_name, alloc_gb, used_gb, max_gb)
        VALUES (cpr_space_snapshot_seq.NEXTVAL, TRUNC(SYSDATE), SYSDATE,
                src.tablespace_name, src.alloc_gb, src.used_gb, src.max_gb);

  l_rows := SQL%ROWCOUNT;
  COMMIT;

  DBMS_OUTPUT.PUT_LINE('Captured/updated ' || l_rows || ' tablespace rows for ' ||
                       TO_CHAR(TRUNC(SYSDATE),'YYYY-MM-DD'));
  DBMS_OUTPUT.PUT_LINE('KEYVAL snapshot_rows=' || l_rows);
  DBMS_OUTPUT.PUT_LINE('KEYVAL snapshot_outcome=ok');
END;
/

PROMPT === capture_space_snapshot.sql complete ===
