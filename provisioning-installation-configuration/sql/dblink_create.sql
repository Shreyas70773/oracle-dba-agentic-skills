-- TIER: T2 | REVERSIBLE | create a database link (idempotent ; drop = reverse)
-- Run via: connect_db provisioning dblink-create "@sql/dblink_create.sql"
-- mechanism: sqlcl-mcp
--
-- Caller DEFINEs before running:
--   DEFINE DBL_NAME    = <link_name>            (Oracle identifier, e.g. SALES_RPT_LINK)
--   DEFINE DBL_PUBLIC  = <Y|N>                  (Y -> PUBLIC database link; default N = private)
--   DEFINE DBL_USER    = <remote_username>      (CONNECT TO user; leave empty for current-user/connected-user link)
--   DEFINE DBL_TNS     = <tns_alias_or_ezconnect>  (USING clause; e.g. SALESDB or host:port/service)
--   DEFINE DBL_MODE    = <NAMED|CURRENT|CONNECTED>  (NAMED = CONNECT TO user IDENTIFIED BY ...,
--                                                    CURRENT = CONNECT TO CURRENT_USER,
--                                                    CONNECTED = connected-user link; default CONNECTED)
--
-- !! SECRET HANDLING !!  This script NEVER takes a remote password. For a NAMED
--    (fixed-user) link, the remote credential MUST be resolved from a per-link
--    Oracle Wallet entry / external password store (e.g. mkstore credential keyed by
--    the USING TNS alias), so the CONNECT TO ... clause carries NO plaintext "IDENTIFIED BY".
--    If your remote schema genuinely requires an inline password, that is a T3 action:
--    use references/runbooks.md and supply it interactively under an approval token —
--    it is NOT done here. (This is why the task is "Partial" automation.)
--
-- Behaviour:
--   * If a link of this name+scope already exists -> NOOP (does NOT silently re-create
--     with possibly different attributes; drop first to change it).
--   * Otherwise CREATE [PUBLIC] DATABASE LINK ... USING '<tns>'.
--   * Reverse: DROP [PUBLIC] DATABASE LINK <name>;  (see dblink_drop.sql)
--
-- 19c vs 23ai: CREATE DATABASE LINK syntax is identical. 23ai still supports the same
-- CONNECT TO / CURRENT_USER / connected-user forms. dba_db_links / all_db_links present
-- in both. (23ai adds schema-level privilege niceties but the DDL below is unchanged.)

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

COLUMN db_link FORMAT A30
COLUMN username FORMAT A20
COLUMN host    FORMAT A40

DECLARE
  v_name   VARCHAR2(128) := UPPER('&DBL_NAME');
  v_pub    VARCHAR2(1)   := UPPER('&DBL_PUBLIC');
  v_user   VARCHAR2(128) := '&DBL_USER';
  v_tns    VARCHAR2(512) := '&DBL_TNS';
  v_mode   VARCHAR2(12)  := UPPER('&DBL_MODE');
  v_cnt    INTEGER;
  v_stmt   VARCHAR2(2000);
  v_owner  VARCHAR2(20);
  v_connect VARCHAR2(512);
BEGIN
  IF v_mode NOT IN ('NAMED','CURRENT','CONNECTED') THEN v_mode := 'CONNECTED'; END IF;
  IF v_pub  NOT IN ('Y','N') THEN v_pub := 'N'; END IF;

  -- Identifier sanity (defence in depth; wrapper also validates).
  IF NOT REGEXP_LIKE(v_name, '^[A-Z][A-Z0-9_$#]{0,127}$') THEN
    RAISE_APPLICATION_ERROR(-20010, 'Invalid link name "'||v_name||'".');
  END IF;
  IF v_tns IS NULL OR v_tns = '' THEN
    RAISE_APPLICATION_ERROR(-20011, 'DBL_TNS (USING clause) is required.');
  END IF;

  -- Reject any attempt to smuggle a plaintext password through DBL_USER.
  IF REGEXP_LIKE(v_user, 'identified\s+by', 'i') OR INSTR(v_user, '/') > 0 THEN
    RAISE_APPLICATION_ERROR(-20012,
      'DBL_USER must be a bare username; remote credentials come from the wallet, never inline.');
  END IF;

  -- Idempotency: does a link of this name + scope already exist?
  IF v_pub = 'Y' THEN
    SELECT COUNT(*) INTO v_cnt FROM dba_db_links WHERE owner = 'PUBLIC' AND db_link = v_name;
  ELSE
    SELECT COUNT(*) INTO v_cnt FROM dba_db_links
     WHERE owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA') AND db_link = v_name;
  END IF;

  IF v_cnt > 0 THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: '||CASE WHEN v_pub='Y' THEN 'PUBLIC ' END
      ||'database link '||v_name||' already exists. (DROP first to redefine.)');
    RETURN;
  END IF;

  -- Build CONNECT clause. For NAMED links the remote credential is wallet-resolved
  -- via the USING alias's external password store; we DO NOT emit IDENTIFIED BY here.
  CASE v_mode
    WHEN 'CURRENT'   THEN v_connect := ' CONNECT TO CURRENT_USER';
    WHEN 'NAMED'     THEN
       IF v_user IS NULL OR v_user = '' THEN
         RAISE_APPLICATION_ERROR(-20013, 'NAMED mode requires DBL_USER (wallet supplies the password).');
       END IF;
       -- Fixed-user link whose password is held in the wallet against the TNS alias.
       v_connect := ' CONNECT TO '||DBMS_ASSERT.ENQUOTE_NAME(v_user, FALSE);
    ELSE             v_connect := ''; -- connected-user link
  END CASE;

  v_owner := CASE WHEN v_pub='Y' THEN 'PUBLIC ' END;
  v_stmt := 'CREATE '||v_owner||'DATABASE LINK '||v_name
            ||v_connect||' USING '''||REPLACE(v_tns,'''','''''')||'''';

  DBMS_OUTPUT.PUT_LINE('ACTION: '||v_stmt);
  EXECUTE IMMEDIATE v_stmt;
  DBMS_OUTPUT.PUT_LINE('OK: created '||v_owner||'database link '||v_name||'.');
END;
/

PROMPT === resulting link(s) ===
SELECT owner, db_link, username, host, created
FROM   dba_db_links
WHERE  db_link = UPPER('&DBL_NAME')
ORDER  BY owner;
