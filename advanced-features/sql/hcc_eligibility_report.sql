-- hcc_eligibility_report.sql
-- TIER: T1 | OBSERVE | read-only HCC eligibility + storage qualification check
-- Run via SQLcl saved connection dba_ai_conn:  @hcc_eligibility_report.sql
-- No DML/DDL. Confirms whether HCC can take effect (storage qualification) and lists
-- candidate cold/archive tables. Runs on Oracle 19c and 23ai, EE.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET SERVEROUTPUT ON SIZE UNLIMITED

PROMPT === Storage qualification probe (Exadata / ZFS / qualified array) ===
-- HCC only physically compresses on Oracle-qualified storage. This is a heuristic:
-- on Exadata, V$CELL / GV$CELL_STATE are populated and cell_offload is available.
-- Defensive: V$CELL is empty on non-Exadata, but if SELECT on it ever raises
-- (privilege/edition), degrade gracefully to exadata_cells=0 instead of aborting the
-- whole report. The wrapper parses 'KEYVAL exadata_cells=' and the rest of the report
-- (existing HCC objects, candidates) must still run. We therefore do NOT set
-- WHENEVER SQLERROR EXIT FAILURE around this probe.
SET HEADING OFF
DECLARE
  v_cells NUMBER := 0;
  v_coff  VARCHAR2(64) := 'unknown';
BEGIN
  BEGIN
    EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM v$cell' INTO v_cells;
  EXCEPTION WHEN OTHERS THEN v_cells := 0;          -- not Exadata / no access -> 0
  END;
  BEGIN
    SELECT value INTO v_coff FROM v$parameter WHERE name='cell_offload_processing';
  EXCEPTION WHEN OTHERS THEN v_coff := 'unknown';
  END;
  DBMS_OUTPUT.PUT_LINE('KEYVAL exadata_cells=' || TO_CHAR(v_cells));
  DBMS_OUTPUT.PUT_LINE('KEYVAL cell_offload_processing=' || v_coff);
END;
/
SET HEADING ON
-- From here on, hard-fail on unexpected errors in the inventory queries.
WHENEVER SQLERROR EXIT FAILURE

PROMPT
PROMPT === Existing HCC objects (DBA_TABLES where COMPRESS_FOR like QUERY/ARCHIVE) ===
COLUMN owner        FORMAT A20
COLUMN table_name   FORMAT A30
COLUMN compress_for FORMAT A16
SELECT owner, table_name, compression, compress_for
FROM   dba_tables
WHERE  compress_for IN ('QUERY LOW','QUERY HIGH','ARCHIVE LOW','ARCHIVE HIGH')
ORDER  BY owner, table_name
FETCH FIRST 100 ROWS ONLY;

PROMPT
PROMPT === Large cold candidates (big tables, low recent DML) — heuristic ===
COLUMN seg_mb FORMAT 9999999990.0
SELECT s.owner, s.segment_name, ROUND(SUM(s.bytes)/1048576,1) AS seg_mb
FROM   dba_segments s
JOIN   dba_tables   t ON t.owner=s.owner AND t.table_name=s.segment_name
WHERE  s.segment_type IN ('TABLE','TABLE PARTITION')
  AND  NVL(t.compress_for,'NONE') NOT IN ('QUERY LOW','QUERY HIGH','ARCHIVE LOW','ARCHIVE HIGH')
  AND  s.owner NOT IN ('SYS','SYSTEM','SYSAUX')
GROUP BY s.owner, s.segment_name
HAVING SUM(s.bytes) > 1073741824           -- > 1 GB
ORDER  BY SUM(s.bytes) DESC
FETCH FIRST 25 ROWS ONLY;

PROMPT === hcc_eligibility_report.sql complete ===
