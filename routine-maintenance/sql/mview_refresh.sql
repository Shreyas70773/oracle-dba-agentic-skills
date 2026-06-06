-- mview_refresh.sql
-- TIER: T2 | REVERSIBLE | refresh a single materialized view (DBMS_MVIEW.REFRESH)
-- Run via SQLcl saved connection dba_ai_conn:
--   DEFINE MV_OWNER=APP DEFINE MV_NAME=SALES_MV DEFINE MV_METHOD=?  then @mview_refresh.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
--
-- Reversible/low-blast-radius: a refresh re-derives the MV contents from its base
-- tables; it never changes base data. A wrong/partial refresh is corrected simply by
-- refreshing again (the MV is a derived copy). We use DBMS_MVIEW.REFRESH with
-- atomic_refresh => TRUE so the MV is never seen empty mid-refresh.
--
-- Idempotent: if the MV is already FRESH and method is FAST ('F') with nothing in the
-- log, the refresh is effectively a no-op; re-running is always safe.
--
-- DEFINE MV_OWNER   schema owning the MV (required)
-- DEFINE MV_NAME    materialized view name (required)
-- DEFINE MV_METHOD  refresh method char: F=fast C=complete P=fast-PCT ?=force (default ?)

SET FEEDBACK OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 200
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE MV_METHOD = ?

PROMPT === MV state BEFORE — DBA_MVIEWS ===
COLUMN owner          FORMAT A20
COLUMN mview_name     FORMAT A30
COLUMN refresh_mode   FORMAT A10
COLUMN refresh_method FORMAT A10
COLUMN staleness      FORMAT A12
COLUMN last_refresh   FORMAT A20
SELECT owner, mview_name, refresh_mode, refresh_method, staleness,
       TO_CHAR(last_refresh_date,'YYYY-MM-DD HH24:MI') AS last_refresh
FROM   dba_mviews
WHERE  owner = UPPER('&&MV_OWNER') AND mview_name = UPPER('&&MV_NAME');

DECLARE
  v_owner  VARCHAR2(128) := UPPER('&&MV_OWNER');
  v_name   VARCHAR2(128) := UPPER('&&MV_NAME');
  v_method VARCHAR2(2)   := '&&MV_METHOD';
  v_cnt    PLS_INTEGER;
BEGIN
  SELECT COUNT(*) INTO v_cnt FROM dba_mviews
   WHERE owner = v_owner AND mview_name = v_name;
  IF v_cnt = 0 THEN
    RAISE_APPLICATION_ERROR(-20021, 'Materialized view '||v_owner||'.'||v_name||' not found.');
  END IF;

  DBMS_MVIEW.REFRESH(
    list           => v_owner||'.'||v_name,
    method         => v_method,
    atomic_refresh => TRUE);
  DBMS_OUTPUT.PUT_LINE('KEYVAL mview_refreshed=1');
  DBMS_OUTPUT.PUT_LINE('Refreshed '||v_owner||'.'||v_name||' (method='||v_method||', atomic)');
END;
/

PROMPT === MV state AFTER (postcheck: staleness should be FRESH) — DBA_MVIEWS ===
SELECT owner, mview_name, staleness,
       TO_CHAR(last_refresh_date,'YYYY-MM-DD HH24:MI') AS last_refresh
FROM   dba_mviews
WHERE  owner = UPPER('&&MV_OWNER') AND mview_name = UPPER('&&MV_NAME');

SET HEADING OFF
SELECT 'KEYVAL mview_staleness=' || staleness
FROM   dba_mviews
WHERE  owner = UPPER('&&MV_OWNER') AND mview_name = UPPER('&&MV_NAME');
SET HEADING ON

PROMPT === mview_refresh.sql complete ===
