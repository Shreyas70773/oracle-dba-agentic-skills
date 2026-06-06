-- TIER: T2 | REVERSIBLE | set a service's CLB_GOAL / GOAL / FAN attributes (idempotent)
--
-- DO NOT invoke this SQL directly. It MUTATES the service (DBMS_SERVICE.MODIFY_SERVICE)
-- and therefore MUST be driven through the gated wrapper scripts/lb_config.sh / .ps1,
-- which enforces the T2 contract (--dry-run default / explicit --execute), validates
-- SVC/CLB/RLB/FAN against an allow-list FIRST, and only reaches the --execute path
-- after the service is confirmed to exist. The wrapper runs this SQL via dba_ai_conn:
--   connect_db rac lb-set "DEFINE SVC=...
--                          DEFINE CLB=...
--                          DEFINE RLB=...
--                          DEFINE FAN=...
--                          @sql/service_set_lb_attrs.sql"
-- (The bare connect_db form above only appears on the wrapper's --execute path.)
--
-- Caller DEFINEs (lb_config.sh/.ps1 validates these against an allow-list FIRST):
--   DEFINE SVC = <service_name>          (network name of an EXISTING service)
--   DEFINE CLB = LONG | SHORT            (connection load balancing goal)
--   DEFINE RLB = NONE | SERVICE_TIME | THROUGHPUT   (runtime LB / GOAL)
--   DEFINE FAN = TRUE | FALSE            (AQ_HA_NOTIFICATIONS; TRUE needed for RLB/FCF)
--
-- Behaviour:
--   * Verifies the service EXISTS in DBA_SERVICES; if not -> prints ERR and exits 1
--     (creation/relocation of cluster-managed services is done by srvctl in the host
--      script, NOT here - this only tunes attributes of an existing service).
--   * If the service already has the requested attributes -> prints NOOP, exits 0.
--   * Otherwise DBMS_SERVICE.MODIFY_SERVICE applies the change, then re-displays.
--
-- IMPORTANT: for CLUSTER-MANAGED (srvctl-created) services on RAC, the cluster is
-- the source of truth. Prefer `srvctl modify service ... -clbgoal/-rlbgoal/-notification`
-- (done by lb_config.sh/.ps1). This SQL path is the single_instance / non-CRS fallback
-- and the verification helper. The wrapper picks the right mechanism for the topology.
--
-- Stable across 19c and 23ai. dba_ai_conn needs EXECUTE on DBMS_SERVICE (granted out of band).

SET FEEDBACK OFF
SET SERVEROUTPUT ON
SET LINESIZE 200
WHENEVER SQLERROR EXIT 1

DECLARE
  v_cnt        INTEGER;
  v_clb        VARCHAR2(10) := UPPER('&CLB');
  v_rlb        VARCHAR2(20) := UPPER('&RLB');
  v_fan        VARCHAR2(5)  := UPPER('&FAN');
  v_cur_clb    VARCHAR2(20);
  v_cur_rlb    VARCHAR2(20);
  v_cur_fan    VARCHAR2(5);
  v_clb_const  BINARY_INTEGER;
  v_rlb_const  BINARY_INTEGER;
  v_changed    BOOLEAN := FALSE;
BEGIN
  -- 1) Service must already exist (we tune, we do not create here).
  SELECT COUNT(*) INTO v_cnt
  FROM   dba_services
  WHERE  UPPER(name) = UPPER('&SVC');

  IF v_cnt = 0 THEN
    DBMS_OUTPUT.PUT_LINE('ERR: service "'||UPPER('&SVC')||
      '" not found in DBA_SERVICES. Create/relocate via srvctl first (host script).');
    RAISE_APPLICATION_ERROR(-20001, 'service not found');
  END IF;

  -- 2) Current attributes.
  SELECT clb_goal,
         goal,
         aq_ha_notifications
    INTO v_cur_clb, v_cur_rlb, v_cur_fan
  FROM   dba_services
  WHERE  UPPER(name) = UPPER('&SVC');

  -- 3) Idempotency: already matching?
  IF v_cur_clb = v_clb AND v_cur_rlb = v_rlb AND v_cur_fan = v_fan THEN
    DBMS_OUTPUT.PUT_LINE('NOOP: service "'||UPPER('&SVC')||
      '" already has CLB_GOAL='||v_clb||' GOAL='||v_rlb||' FAN='||v_fan||'.');
  ELSE
    -- Map textual goals to DBMS_SERVICE constants.
    v_clb_const := CASE v_clb
                     WHEN 'SHORT' THEN DBMS_SERVICE.CLB_GOAL_SHORT
                     ELSE DBMS_SERVICE.CLB_GOAL_LONG
                   END;
    v_rlb_const := CASE v_rlb
                     WHEN 'SERVICE_TIME' THEN DBMS_SERVICE.GOAL_SERVICE_TIME
                     WHEN 'THROUGHPUT'   THEN DBMS_SERVICE.GOAL_THROUGHPUT
                     ELSE DBMS_SERVICE.GOAL_NONE
                   END;

    DBMS_SERVICE.MODIFY_SERVICE(
      service_name        => '&SVC',
      clb_goal            => v_clb_const,
      goal                => v_rlb_const,
      aq_ha_notifications => (v_fan = 'TRUE'));
    v_changed := TRUE;
    DBMS_OUTPUT.PUT_LINE('OK: modified service "'||UPPER('&SVC')||
      '" -> CLB_GOAL='||v_clb||' GOAL='||v_rlb||' FAN='||v_fan||'.');
  END IF;
END;
/

-- Echo resulting state for the operator / wrapper postcheck.
COLUMN name     FORMAT A30 HEADING 'SERVICE'
COLUMN goal     FORMAT A14 HEADING 'GOAL(RLB)'
COLUMN clb_goal FORMAT A10 HEADING 'CLB_GOAL'
COLUMN aq_ha_notifications FORMAT A6 HEADING 'FAN?'
SELECT name, goal, clb_goal, aq_ha_notifications
FROM   dba_services
WHERE  UPPER(name) = UPPER('&SVC');
