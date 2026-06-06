-- chargeback_report.sql
-- TIER: T1 | OBSERVE | read-only chargeback / showback report (cost allocation)
-- Run via SQLcl MCP (run-sql) on the saved connection dba_ai_conn:  @chargeback_report.sql
-- Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
-- No DML/DDL. No secrets. Emits human tables PLUS machine-parseable KEYVAL lines.
--
-- Allocates consumption to a "tenant" dimension and applies a rate card to produce
-- a showback (informational) or chargeback (billed) figure. Tenant resolution
-- order, all configurable via DEFINEs below:
--   - PDB   : con_id / pdb name  (multitenant)               [default dimension]
--   - SCHEMA: segment owner                                  (set tenant_dim=SCHEMA)
-- Rate card defaults are placeholders ($/GB-month storage, $/AAS-month compute).
-- A persisted rate card + monthly usage history live in the optional repo tables
-- CPR_RATE_CARD / CPR_CHARGEBACK_SNAPSHOT (created via runbook #chargeback-repo).
-- If those are absent the report falls back to the inline DEFINE rates and live
-- consumption, so it still works out-of-the-box (this is the "Partial" automation).

SET FEEDBACK OFF
SET HEADING OFF
SET LINESIZE 220
SET PAGESIZE 300
SET SERVEROUTPUT ON SIZE UNLIMITED
WHENEVER SQLERROR EXIT FAILURE
WHENEVER OSERROR  EXIT FAILURE

-- Dimension + fallback rate card (used only when CPR_RATE_CARD is absent).
DEFINE tenant_dim       = PDB
DEFINE rate_storage_gb  = 0.12      -- $ per GB-month of allocated storage
DEFINE rate_compute_aas = 45.00     -- $ per average-active-session-month of compute
DEFINE period_label     = "current"

DECLARE
  l_dim        VARCHAR2(16) := UPPER('&tenant_dim');
  l_rate_stor  NUMBER := &rate_storage_gb;
  l_rate_comp  NUMBER := &rate_compute_aas;
  l_has_rates  NUMBER := 0;
  l_total      NUMBER := 0;
  l_is_cdb     VARCHAR2(3);

  PROCEDURE line(p_tenant VARCHAR2, p_storage_gb NUMBER, p_aas NUMBER,
                 p_stor_cost NUMBER, p_comp_cost NUMBER) IS
  BEGIN
    l_total := l_total + p_stor_cost + p_comp_cost;
    DBMS_OUTPUT.PUT_LINE(
      RPAD(p_tenant,26) ||
      'storage_gb=' || RPAD(TO_CHAR(ROUND(p_storage_gb,2)),12) ||
      'aas=' || RPAD(NVL(TO_CHAR(ROUND(p_aas,3)),'n/a'),10) ||
      'storage_$=' || RPAD(TO_CHAR(ROUND(p_stor_cost,2)),12) ||
      'compute_$=' || RPAD(NVL(TO_CHAR(ROUND(p_comp_cost,2)),'0'),12) ||
      'total_$=' || TO_CHAR(ROUND(p_stor_cost + p_comp_cost,2)));
    DBMS_OUTPUT.PUT_LINE('KEYVAL chargeback_' || REPLACE(p_tenant,' ','_') || '_total=' ||
                         TO_CHAR(ROUND(p_stor_cost + p_comp_cost,2)));
  END line;
BEGIN
  -- Use persisted rate card if present.
  BEGIN
    SELECT COUNT(*) INTO l_has_rates
    FROM all_tables
    WHERE table_name = 'CPR_RATE_CARD'
      AND owner = SYS_CONTEXT('USERENV','CURRENT_SCHEMA');
  EXCEPTION WHEN OTHERS THEN l_has_rates := 0;
  END;

  IF l_has_rates > 0 THEN
    BEGIN
      EXECUTE IMMEDIATE 'SELECT rate_storage_gb, rate_compute_aas FROM cpr_rate_card '||
                        'WHERE effective_to IS NULL FETCH FIRST 1 ROWS ONLY'
        INTO l_rate_stor, l_rate_comp;
      DBMS_OUTPUT.PUT_LINE('-- rate card source: CPR_RATE_CARD (effective)');
    EXCEPTION WHEN OTHERS THEN
      DBMS_OUTPUT.PUT_LINE('-- CPR_RATE_CARD present but no effective row; using inline DEFINE rates.');
    END;
  ELSE
    DBMS_OUTPUT.PUT_LINE('-- rate card source: inline DEFINE defaults (see runbook #chargeback-repo to persist).');
  END IF;

  DBMS_OUTPUT.PUT_LINE('================ CHARGEBACK / SHOWBACK (' || '&period_label' || ') ================');
  DBMS_OUTPUT.PUT_LINE('Dimension=' || l_dim ||
                       '  rate_storage=$' || l_rate_stor || '/GB-mo' ||
                       '  rate_compute=$' || l_rate_comp || '/AAS-mo');

  SELECT cdb INTO l_is_cdb FROM v$database;

  IF l_dim = 'PDB' AND l_is_cdb = 'YES' THEN
    -- Per-PDB storage from CDB_DATA_FILES; compute split by per-PDB AAS share.
    FOR r IN (
      SELECT p.name AS tenant,
             ROUND(NVL(s.gb,0),2) AS storage_gb,
             ROUND(NVL(m.aas,0),4) AS aas
      FROM   v$pdbs p
      LEFT JOIN (
        SELECT con_id, SUM(bytes)/1073741824 AS gb
        FROM   cdb_data_files GROUP BY con_id
      ) s ON s.con_id = p.con_id
      LEFT JOIN (
        SELECT con_id, AVG(value) AS aas
        FROM   v$con_sysmetric
        WHERE  metric_name = 'Average Active Sessions'
        GROUP  BY con_id
      ) m ON m.con_id = p.con_id
      WHERE  p.name <> 'PDB$SEED'
      ORDER  BY storage_gb DESC
    ) LOOP
      line(r.tenant, r.storage_gb, r.aas,
           r.storage_gb * l_rate_stor, r.aas * l_rate_comp);
    END LOOP;

  ELSE
    -- SCHEMA dimension (or non-CDB): storage by segment owner; compute not split
    -- per-schema cheaply, so compute is reported at instance level separately.
    FOR r IN (
      SELECT owner AS tenant, ROUND(SUM(bytes)/1073741824,2) AS storage_gb
      FROM   dba_segments
      WHERE  owner NOT IN ('SYS','SYSTEM','OUTLN','XDB','GSMADMIN_INTERNAL',
                           'AUDSYS','DBSNMP','APPQOSSYS','ORDDATA','MDSYS','CTXSYS')
      GROUP  BY owner
      HAVING SUM(bytes)/1073741824 >= 0.01
      ORDER  BY storage_gb DESC
      FETCH FIRST 50 ROWS ONLY
    ) LOOP
      line(r.tenant, r.storage_gb, NULL, r.storage_gb * l_rate_stor, 0);
    END LOOP;

    DECLARE l_aas NUMBER;
    BEGIN
      SELECT ROUND(MAX(CASE WHEN metric_name='Average Active Sessions' THEN value END),4)
        INTO l_aas FROM v$sysmetric WHERE group_id = 2;
      DBMS_OUTPUT.PUT_LINE('-- instance-level compute (not split per schema): AAS=' ||
        NVL(TO_CHAR(l_aas),'n/a') || ' => $' || ROUND(NVL(l_aas,0)*l_rate_comp,2) || '/mo');
    END;
  END IF;

  DBMS_OUTPUT.PUT_LINE('-------------------------------------------------------------------');
  DBMS_OUTPUT.PUT_LINE('TOTAL ALLOCATED $/month: ' || TO_CHAR(ROUND(l_total,2)));
  DBMS_OUTPUT.PUT_LINE('KEYVAL chargeback_total_month=' || TO_CHAR(ROUND(l_total,2)));
  DBMS_OUTPUT.PUT_LINE('===================================================================');
END;
/

PROMPT === chargeback_report.sql complete ===
