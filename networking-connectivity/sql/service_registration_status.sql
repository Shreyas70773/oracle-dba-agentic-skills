-- TIER: T1 | OBSERVE | report dynamic vs static service registration state (read-only)
-- Run via: connect_db networking svc-reg-status "@sql/service_registration_status.sql"
-- Mechanism: sqlcl-mcp (run-sql on dba_ai_conn)
--
-- Shows what the instance is registering with its listeners and how:
--   * instance-level registration parameters (service_names, local_listener,
--     remote_listener, dispatchers) that DRIVE dynamic registration
--   * services the instance currently publishes (DBA_SERVICES / V$ACTIVE_SERVICES)
--   * per-instance registration state where available
-- Changes nothing. Stable across Oracle 19c and 23ai (EE, single_instance / Data Guard).
--
-- Read this together with `lsnrctl status <listener>` on the host: a service that
-- appears here but shows "UNKNOWN" in lsnrctl is STATICALLY registered (SID_LIST in
-- listener.ora); a service shown as "READY"/"BLOCKED" is DYNAMICALLY registered by PMON.

SET FEEDBACK OFF
SET HEADING ON
SET LINESIZE 200
SET PAGESIZE 200
SET TRIMSPOOL ON
WHENEVER SQLERROR EXIT 1

COLUMN name   FORMAT A40
COLUMN value  FORMAT A120

PROMPT === Registration-driving instance parameters ===
SELECT name, value
FROM   v$parameter
WHERE  name IN ('service_names','local_listener','remote_listener',
                'dispatchers','db_domain','instance_name')
ORDER  BY name;

PROMPT
PROMPT === Services published by this database (DBA_SERVICES) ===
COLUMN service_name      FORMAT A40
COLUMN network_name      FORMAT A40
COLUMN pdb               FORMAT A20
SELECT name AS service_name,
       network_name,
       pdb
FROM   dba_services
ORDER  BY name;

PROMPT
PROMPT === Currently active services (V$ACTIVE_SERVICES) ===
COLUMN service_name FORMAT A40
COLUMN network_name FORMAT A40
SELECT name AS service_name,
       network_name,
       creation_date
FROM   v$active_services
ORDER  BY name;

PROMPT
PROMPT === Dispatchers / shared server (only relevant to dynamic dispatcher reg) ===
COLUMN network FORMAT A60
COLUMN status  FORMAT A12
SELECT name, network, status
FROM   v$dispatcher
ORDER  BY name;

PROMPT
PROMPT === Hint ===
PROMPT * To FORCE an immediate dynamic re-registration with the listener, run the
PROMPT   T2 action: ALTER SYSTEM REGISTER;  (see sql/force_service_registration.sql)
PROMPT * Services shown UNKNOWN by lsnrctl are STATIC (listener.ora SID_LIST); manage
PROMPT   those via scripts/listener_create_config.{sh,ps1}.
PROMPT === end of service registration status ===
