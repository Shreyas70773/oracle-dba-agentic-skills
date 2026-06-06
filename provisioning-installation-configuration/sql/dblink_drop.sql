-- TIER: T2 | REVERSIBLE | drop a database link (idempotent reverse of dblink_create)
-- Run via: connect_db provisioning dblink-drop "@sql/dblink_drop.sql"
-- mechanism: sqlcl-mcp
--
-- Caller DEFINEs:
--   DEFINE DBL_NAME   = <link_name>
--   DEFINE DBL_PUBLIC = <Y|N>   (must match the scope of the link being dropped)
--
-- Behaviour:
--   * If the link does not exist in that scope -> NOOP (exit 0).
--   * Otherwise DROP [PUBLIC] DATABASE LINK <name>.
-- Reverse: re-create with dblink_create.sql. Dropping a link does not affect data;
-- it only removes the connection definition (low blast radius -> T2).
--
-- 19c vs 23ai: DROP [PUBLIC] DATABASE LINK syntax identical.

SET FEEDBACK OFF
SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT 1

DECLARE
  v_name VARCHAR2(128) := UPPER('&DBL_NAME');
  v_pub  VARCHAR2(1)   := UPPER('&DBL_PUBLIC');
  v_cnt  INTEGER;
  v_stmt VARCHAR2(512);
BEGIN
  IF v_pub NOT IN ('Y','N') THEN v_pub := 'N'; END IF;
  IF NOT REGEXP_LIKE(v_name, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20020, 'Invalid link name "'||v_name||'".');
  END IF;

  IF v_pub = 'Y' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_db_links WHERE owner = 'PUBLIC' AND db_link = v_name;
  ELSE
    SELECT COUNT(*) INTO v_cnt FROM dba_db_links
     WHERE owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA') AND db_link = v_name;
  END IF;

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: '||CASE WHEN v_pub='Y' THEN 'PUBLIC ' END
      ||'database link '||v_name||' does not exist.');
    RETURN;
  END IF;

  v_stmt := 'DROP '||CASE WHEN v_pub='Y' THEN 'PUBLIC ' END||'DATABASE LINK '||v_name;
  DBMS_OUTPUT.PUT_LINE('ACTION: '||v_stmt);
  EXECUTE IMMEDIATE v_stmt;
  DBMS_OUTPUT.PUT_LINE('OK: dropped '||CASE WHEN v_pub='Y' THEN 'PUBLIC ' END
    ||'database link '||v_name||'.');
END;
/

PROMPT === remaining link(s) of this name (expect none) ===
SELECT owner, db_link FROM dba_db_links WHERE db_link = UPPER('&DBL_NAME');
