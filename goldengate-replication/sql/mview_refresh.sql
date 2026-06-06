-- mview_refresh.sql
-- TIER: T2 | REVERSIBLE | on-demand materialized-view refresh (re-runnable / idempotent)
-- Run via SQLcl saved connection dba_ai_conn, driven by scripts/mview_refresh.{sh,ps1}.
-- The wrapper enforces the --dry-run-default / --execute contract; this script is the
-- EXECUTE-path payload and must only be invoked once the wrapper has confirmed intent.
-- Runs on Oracle 19c and 23ai, Enterprise Edition.
--
-- Why this is T2 / reversible: a refresh recomputes the MV from its master(s); it does
-- not drop or destroy the MV definition or master data. Re-running it is safe (it just
-- re-syncs). It IS, however, a real workload (can be heavy / hold resources), hence T2
-- with dry-run default rather than T1.
--
-- Inputs (DEFINEd by the wrapper before @-calling this file):
--   MV_LIST   = comma-separated "OWNER.MVIEW" list, OR a refresh-group name (see MV_KIND)
--   MV_KIND   = MVIEW | GROUP        (default MVIEW)
--   MV_METHOD = F (fast) | C (complete) | ? (force) | A (always)  (default ?)
--   MV_ATOMIC = TRUE | FALSE         (atomic refresh; default TRUE)
--
-- Idempotency: the wrapper skips the call entirely when DBA_MVIEWS.STALENESS='FRESH'
-- for every target (no-op). This script also tolerates re-invocation: refreshing an
-- already-fresh MV with method '?' is effectively a no-op inside DBMS_MVIEW.
--
-- 19c vs 23ai (refresh GROUP path):
--   The refresh-group API (DBMS_REFRESH.REFRESH / DBA_RGROUP / DBA_RCHILD) is the LEGACY
--   Advanced-Replication mechanism. It is present on 19c but DESUPPORTED / not the
--   recommended MV-refresh path on 23ai. So GROUP refresh is NOT identical across the
--   two editions. We do NOT assume DBMS_REFRESH exists: we probe the dictionary at
--   runtime. If DBMS_REFRESH is available (19c) we use it; if it is absent (23ai) we
--   transparently fall back to iterating DBMS_MVIEW.REFRESH over the group's member MVs
--   (resolved from DBA_RGROUP/DBA_RCHILD while they still exist) -- so the documented
--   --group path stays valid on both editions instead of raising a raw ORA error under
--   WHENEVER SQLERROR EXIT FAILURE. If neither path can resolve members, we fail with a
--   clear KEYVAL pointing at the runbook rather than an opaque package error.

DEFINE MV_LIST   = ""
DEFINE MV_KIND   = MVIEW
DEFINE MV_METHOD = ?
DEFINE MV_ATOMIC = TRUE

SET FEEDBACK OFF
SET HEADING OFF
SET SERVEROUTPUT ON SIZE UNLIMITED
SET LINESIZE 220
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DECLARE
  c_list      CONSTANT VARCHAR2(4000) := '&MV_LIST';
  c_kind      CONSTANT VARCHAR2(16)   := UPPER('&MV_KIND');
  c_method    CONSTANT VARCHAR2(64)   := '&MV_METHOD';
  c_atomic    CONSTANT BOOLEAN        := (UPPER('&MV_ATOMIC') = 'TRUE');
  v_t0        TIMESTAMP := SYSTIMESTAMP;
  v_secs      NUMBER;
  v_has_refresh  PLS_INTEGER;   -- 1 if DBMS_REFRESH package is callable (19c legacy path)
  v_members      PLS_INTEGER := 0;
  v_grp_owner    VARCHAR2(128);
  v_grp_name     VARCHAR2(128);
  v_cur          SYS_REFCURSOR;
  v_mv           VARCHAR2(261);
BEGIN
  IF c_list IS NULL OR TRIM(c_list) IS NULL THEN
    RAISE_APPLICATION_ERROR(-20001, 'MV_LIST is empty; nothing to refresh.');
  END IF;

  IF c_kind = 'GROUP' THEN
    -- Legacy refresh-group path (DBMS_REFRESH/DBA_RGROUP/DBA_RCHILD) is 19c-only;
    -- DESUPPORTED on 23ai. ALL references to the legacy package/views below go through
    -- DYNAMIC SQL so this anonymous block COMPILES on a 23ai DB where they are absent
    -- (a static DBMS_REFRESH.REFRESH or "FROM dba_rchild" would raise PLS-00201 at
    -- compile time and take down the whole block before the runtime guard could run).
    SELECT COUNT(*) INTO v_has_refresh
      FROM all_objects
     WHERE owner = 'SYS' AND object_name = 'DBMS_REFRESH' AND object_type = 'PACKAGE';

    IF v_has_refresh > 0 THEN
      -- 19c: native refresh-group refresh keeps the member MVs transactionally consistent.
      DBMS_OUTPUT.PUT_LINE('Refreshing refresh group(s) [DBMS_REFRESH]: ' || c_list);
      EXECUTE IMMEDIATE 'BEGIN DBMS_REFRESH.REFRESH(name => :n); END;' USING c_list;
    ELSE
      -- 23ai: DBMS_REFRESH/refresh groups removed. Fall back to refreshing each member
      -- MV via DBMS_MVIEW. Resolve OWNER.GROUP -> members from DBA_RCHILD if still present.
      DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_group_api=unavailable_falling_back_to_dbms_mview');
      v_grp_owner := UPPER(REGEXP_SUBSTR(c_list, '[^.]+', 1, 1));
      v_grp_name  := UPPER(REGEXP_SUBSTR(c_list, '[^.]+', 1, 2));
      IF v_grp_name IS NULL THEN v_grp_name := v_grp_owner; v_grp_owner := NULL; END IF;
      BEGIN
        OPEN v_cur FOR
          'SELECT owner || ''.'' || name FROM dba_rchild
            WHERE name = :n AND (:o IS NULL OR owner = :o)'
          USING v_grp_name, v_grp_owner, v_grp_owner;
        LOOP
          FETCH v_cur INTO v_mv;
          EXIT WHEN v_cur%NOTFOUND;
          DBMS_OUTPUT.PUT_LINE('Refreshing group member [DBMS_MVIEW]: ' || v_mv
                               || ' method=' || c_method);
          DBMS_MVIEW.REFRESH(list           => v_mv,
                             method         => c_method,
                             atomic_refresh => c_atomic);
          v_members := v_members + 1;
        END LOOP;
        CLOSE v_cur;
      EXCEPTION
        WHEN OTHERS THEN
          IF v_cur%ISOPEN THEN CLOSE v_cur; END IF;
          -- ORA-00942 (DBA_RCHILD absent) or any resolution failure -> fall through to
          -- the v_members=0 guard below, which raises a clear runbook-pointing error.
          NULL;
      END;
      IF v_members = 0 THEN
        RAISE_APPLICATION_ERROR(-20002,
          'Refresh group "' || c_list || '" could not be resolved on this database '
          || '(DBMS_REFRESH unavailable and no DBA_RCHILD members found). Refresh groups '
          || 'are 19c-only -- on 23ai re-run mview_refresh with --mviews and the member MV '
          || 'list (see references/version-notes.md, Materialized-view replication).');
      END IF;
      DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_group_members=' || TO_CHAR(v_members));
    END IF;
  ELSE
    -- One or more named MVs. DBMS_MVIEW.REFRESH takes a CSV list + a per-MV method
    -- string (one method char per MV, or a single char applied to all).
    DBMS_OUTPUT.PUT_LINE('Refreshing materialized view(s): ' || c_list
                         || ' method=' || c_method
                         || ' atomic=' || CASE WHEN c_atomic THEN 'TRUE' ELSE 'FALSE' END);
    DBMS_MVIEW.REFRESH(list           => c_list,
                       method         => c_method,
                       atomic_refresh => c_atomic);
  END IF;

  v_secs := EXTRACT(SECOND FROM (SYSTIMESTAMP - v_t0))
            + EXTRACT(MINUTE FROM (SYSTIMESTAMP - v_t0)) * 60;
  DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_outcome=ok');
  DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_elapsed_sec=' || TO_CHAR(ROUND(v_secs, 1)));
EXCEPTION
  WHEN OTHERS THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_outcome=fail');
    DBMS_OUTPUT.PUT_LINE('KEYVAL refresh_error=' || SUBSTR(SQLERRM, 1, 180));
    RAISE;
END;
/

PROMPT === mview_refresh.sql complete ===
