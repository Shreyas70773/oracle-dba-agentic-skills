-- mview_status.sql
-- TIER: T1 | OBSERVE | read-only materialized-view replication health + staleness
-- Run via SQLcl saved connection dba_ai_conn:  @mview_status.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. KEYVAL lines at the end are machine-parseable.
--
-- Materialized-view "replication" = MVs (often over DB links) refreshed on a schedule
-- or on demand. This report covers freshness/staleness, last-refresh outcomes, refresh
-- groups, and MV-log backlog on master tables. Use BEFORE mview_refresh.{sh,ps1}
-- (T2) decides whether a refresh is actually needed (idempotency input).
--
-- Optional define: a single MV owner.name to focus on (default ALL).
DEFINE MV_OWNER = ALL
DEFINE MV_NAME  = ALL

-- 19c vs 23ai: the legacy refresh-group dictionary (DBA_RGROUP / DBA_RCHILD /
-- DBA_MVIEW_REFRESH_TIMES) belongs to Advanced Replication / DBMS_REFRESH, which is
-- DESUPPORTED on 23ai. Those views may be ABSENT there. We probe for each view before
-- querying it and print a NOTE when it is missing, so an absent view reports cleanly
-- instead of emitting a raw ORA-00942. The core DBA_MVIEWS / DBA_MVIEW_LOGS reporting
-- below works identically on both editions.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 220
SET PAGESIZE 200
SET TRIMSPOOL ON
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR CONTINUE
WHENEVER OSERROR  EXIT FAILURE

PROMPT === Materialized views: freshness + last refresh — DBA_MVIEWS / DBA_MVIEW_ANALYSIS ===
COLUMN owner          FORMAT A18
COLUMN mview_name     FORMAT A28
COLUMN staleness      FORMAT A12
COLUMN refresh_mode   FORMAT A8
COLUMN refresh_method FORMAT A8
COLUMN last_refresh   FORMAT A20
SELECT owner                                       AS owner,
       mview_name                                  AS mview_name,
       staleness                                   AS staleness,
       refresh_mode                                AS refresh_mode,
       refresh_method                              AS refresh_method,
       TO_CHAR(last_refresh_date,'YYYY-MM-DD HH24:MI') AS last_refresh
FROM   dba_mviews
WHERE  ('&MV_OWNER' = 'ALL' OR owner = UPPER('&MV_OWNER'))
  AND  ('&MV_NAME'  = 'ALL' OR mview_name = UPPER('&MV_NAME'))
ORDER  BY DECODE(staleness,'FRESH',1,0), owner, mview_name;

PROMPT
PROMPT === Refresh groups (grouped/atomic refresh) — DBA_RGROUP / DBA_RCHILD (19c legacy; may be absent on 23ai) ===
-- Guarded: query the legacy refresh-group views only if they exist; else print a NOTE.
SET HEADING OFF
-- NOTE: the legacy views are referenced via DYNAMIC SQL (ref cursor) so the block
-- COMPILES even when DBA_RGROUP/DBA_RCHILD are absent (static SQL would raise
-- PLS-00201 at compile time and defeat the runtime guard).
DECLARE
  v_has_rgroup PLS_INTEGER;
  v_count      PLS_INTEGER := 0;
  v_cur        SYS_REFCURSOR;
  v_owner      VARCHAR2(128);
  v_name       VARCHAR2(128);
  v_children   NUMBER;
  v_next       VARCHAR2(20);
  v_intvl      VARCHAR2(200);
BEGIN
  SELECT COUNT(*) INTO v_has_rgroup
    FROM all_views WHERE owner = 'SYS' AND view_name = 'DBA_RGROUP';
  IF v_has_rgroup = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: DBA_RGROUP not present on this database '
      || '(refresh groups / DBMS_REFRESH are desupported on 23ai) — section skipped.');
  ELSE
    OPEN v_cur FOR
      'SELECT g.owner, g.name,
              (SELECT COUNT(*) FROM dba_rchild c
                WHERE c.owner = g.owner AND c.name = g.name),
              TO_CHAR(g.next_date,''YYYY-MM-DD HH24:MI''), g.interval
         FROM dba_rgroup g ORDER BY g.owner, g.name';
    LOOP
      FETCH v_cur INTO v_owner, v_name, v_children, v_next, v_intvl;
      EXIT WHEN v_cur%NOTFOUND;
      DBMS_OUTPUT.PUT_LINE(RPAD(v_owner,18) || ' ' || RPAD(v_name,28) || ' '
        || 'children=' || v_children || ' next=' || NVL(v_next,'-')
        || ' interval=' || NVL(v_intvl,'-'));
      v_count := v_count + 1;
    END LOOP;
    CLOSE v_cur;
    IF v_count = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOTE: no refresh groups defined.');
    END IF;
  END IF;
END;
/
SET HEADING ON

PROMPT
PROMPT === Last refresh outcome / errors — DBA_MVIEW_REFRESH_TIMES (19c legacy; may be absent on 23ai) ===
-- Guarded the same way as the refresh-group section above.
SET HEADING OFF
-- Dynamic SQL (ref cursor) so the block compiles when the view is absent (see note above).
-- &MV_OWNER is substituted by SQLcl before this PL/SQL runs.
DECLARE
  v_has_times PLS_INTEGER;
  v_count     PLS_INTEGER := 0;
  v_cur       SYS_REFCURSOR;
  v_owner     VARCHAR2(128);
  v_mview     VARCHAR2(128);
  v_last      VARCHAR2(20);
BEGIN
  SELECT COUNT(*) INTO v_has_times
    FROM all_views WHERE owner = 'SYS' AND view_name = 'DBA_MVIEW_REFRESH_TIMES';
  IF v_has_times = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOTE: DBA_MVIEW_REFRESH_TIMES not present on this database '
      || '(legacy Advanced-Replication view, desupported on 23ai) — use DBA_MVIEWS.'
      || 'LAST_REFRESH_DATE above instead. Section skipped.');
  ELSE
    OPEN v_cur FOR
      'SELECT owner, mview_name, TO_CHAR(last_refresh,''YYYY-MM-DD HH24:MI:SS'')
         FROM dba_mview_refresh_times
        WHERE (''&MV_OWNER'' = ''ALL'' OR owner = UPPER(''&MV_OWNER''))
        ORDER BY last_refresh ASC NULLS FIRST
        FETCH FIRST 50 ROWS ONLY';
    LOOP
      FETCH v_cur INTO v_owner, v_mview, v_last;
      EXIT WHEN v_cur%NOTFOUND;
      DBMS_OUTPUT.PUT_LINE(RPAD(v_owner,18) || ' ' || RPAD(v_mview,28) || ' '
        || NVL(v_last,'-'));
      v_count := v_count + 1;
    END LOOP;
    CLOSE v_cur;
    IF v_count = 0 THEN
      DBMS_OUTPUT.PUT_LINE('NOTE: no rows in DBA_MVIEW_REFRESH_TIMES for the selected owner.');
    END IF;
  END IF;
END;
/
SET HEADING ON

PROMPT
PROMPT === MV log backlog on master tables (rows pending fast refresh) — DBA_MVIEW_LOGS ===
-- A growing MV log usually means a dependent MV is not refreshing (replication stalled).
COLUMN log_owner FORMAT A18
COLUMN master    FORMAT A28
COLUMN log_table FORMAT A28
SELECT log_owner                                   AS log_owner,
       master                                      AS master,
       log_table                                   AS log_table
FROM   dba_mview_logs
ORDER  BY log_owner, master
FETCH FIRST 50 ROWS ONLY;

PROMPT
PROMPT === DB-level summary (KEYVAL lines, machine-parseable) ===
SET HEADING OFF
SELECT 'KEYVAL mview_total=' || TO_CHAR(COUNT(*)) FROM dba_mviews
 WHERE ('&MV_OWNER' = 'ALL' OR owner = UPPER('&MV_OWNER'));
SELECT 'KEYVAL mview_stale=' || TO_CHAR(COUNT(*)) FROM dba_mviews
 WHERE staleness NOT IN ('FRESH','UNKNOWN')
   AND ('&MV_OWNER' = 'ALL' OR owner = UPPER('&MV_OWNER'));
SELECT 'KEYVAL mview_needs_compile=' || TO_CHAR(COUNT(*)) FROM dba_mviews
 WHERE compile_state <> 'VALID'
   AND ('&MV_OWNER' = 'ALL' OR owner = UPPER('&MV_OWNER'));
-- Guarded: emit refresh_group_count only if DBA_RGROUP exists (absent on 23ai); else -1.
DECLARE
  v_has PLS_INTEGER; v_n PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_has FROM all_views WHERE owner='SYS' AND view_name='DBA_RGROUP';
  IF v_has = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_group_count=-1');  -- -1 = view unavailable (23ai)
  ELSE
    EXECUTE IMMEDIATE 'SELECT COUNT(*) FROM dba_rgroup' INTO v_n;
    DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_group_count=' || TO_CHAR(v_n));
  END IF;
END;
/
SET HEADING ON

PROMPT === mview_status.sql complete ===
