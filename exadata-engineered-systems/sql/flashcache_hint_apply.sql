-- flashcache_hint_apply.sql
-- TIER: T2 | REVERSIBLE | set a segment's CELL_FLASH_CACHE attribute (KEEP/DEFAULT/NONE)
-- Run via SQLcl saved connection dba_ai_conn:
--   @flashcache_hint_apply.sql "OWNER" "TABLE_NAME" "KEEP"
-- Mechanism: sqlcl-mcp (run-sql). REVERSIBLE: setting CELL_FLASH_CACHE is a metadata
-- attribute on the segment; you revert by setting it back to DEFAULT (the prior
-- value is printed). It does NOT move data or change the segment's contents.
-- Idempotent: if the attribute already equals the requested value, it no-ops.
-- Runs on Oracle 19c and 23ai EE (single_instance + Data Guard).
--
-- This is the IN-DB half of flash cache tuning: hint the Exadata Smart Flash Cache
-- to KEEP a hot small table/index pinned. The cell-side flashcache sizing/creation
-- (cellcli CREATE/ALTER FLASHCACHE) is host-side and DESTRUCTIVE -> runbook
-- references/runbooks.md#flashcache-tuning.
--
-- Args:  &1 = owner, &2 = table name, &3 = KEEP|DEFAULT|NONE  (default report-only)
-- Only TABLE attributes are altered here (the most common pin target). Index/LOB
-- variants follow the same ALTER ... STORAGE(CELL_FLASH_CACHE ...) form.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 100
SET VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

DEFINE seg_owner = "&1"
DEFINE seg_name  = "&2"
DEFINE seg_mode  = "&3"

PROMPT === Current CELL_FLASH_CACHE attribute (record to roll back) ===
COLUMN owner            FORMAT A22
COLUMN table_name       FORMAT A30
COLUMN cell_flash_cache FORMAT A18
SELECT owner, table_name, cell_flash_cache
FROM   dba_tables
WHERE  UPPER(owner) = UPPER('&seg_owner')
  AND  UPPER(table_name) = UPPER('&seg_name');

SET SERVEROUTPUT ON
DECLARE
  v_owner VARCHAR2(128) := UPPER(TRIM('&seg_owner'));
  v_name  VARCHAR2(128) := UPPER(TRIM('&seg_name'));
  v_mode  VARCHAR2(16)  := UPPER(TRIM('&seg_mode'));
  v_cur   VARCHAR2(16);
  v_cnt   NUMBER;
BEGIN
  IF v_owner IS NULL OR v_name IS NULL OR v_mode IS NULL
     OR v_owner = '' OR v_name = '' OR v_mode = '' THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL flashcache_apply=report_only (owner/table/mode not all supplied)');
    RETURN;
  END IF;

  IF v_mode NOT IN ('KEEP','DEFAULT','NONE') THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL flashcache_apply_outcome=blocked reason=bad_mode mode=' || v_mode ||
                         ' (allowed: KEEP, DEFAULT, NONE)');
    RETURN;
  END IF;

  SELECT COUNT(*), MAX(NVL(cell_flash_cache,'DEFAULT'))
    INTO v_cnt, v_cur
  FROM   dba_tables
  WHERE  owner = v_owner AND table_name = v_name;

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL flashcache_apply_outcome=blocked reason=table_not_found seg=' ||
                         v_owner || '.' || v_name);
    RETURN;
  END IF;

  IF v_cur = v_mode THEN
    DBMS_OUTPUT.PUT_LINE('KEYVAL flashcache_apply_outcome=noop reason=already_set seg=' ||
                         v_owner || '.' || v_name || ' mode=' || v_mode);
    RETURN;
  END IF;

  EXECUTE IMMEDIATE 'ALTER TABLE "' || v_owner || '"."' || v_name ||
                    '" STORAGE (CELL_FLASH_CACHE ' || v_mode || ')';
  DBMS_OUTPUT.PUT_LINE('KEYVAL flashcache_apply_outcome=ok seg=' || v_owner || '.' || v_name ||
                       ' mode=' || v_mode || ' previous=' || v_cur);
END;
/
SET SERVEROUTPUT OFF

PROMPT === CELL_FLASH_CACHE attribute AFTER change (postcheck) ===
SELECT owner, table_name, cell_flash_cache
FROM   dba_tables
WHERE  UPPER(owner) = UPPER('&seg_owner')
  AND  UPPER(table_name) = UPPER('&seg_name');

PROMPT === flashcache_hint_apply.sql complete ===
