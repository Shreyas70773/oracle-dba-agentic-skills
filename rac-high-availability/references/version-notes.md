# RAC / High Availability - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the rac-high-availability skill — Grid
Infrastructure / Clusterware (`crsctl`/`srvctl`/`olsnodes`/`ocrconfig`/`ocrcheck`/
`cluvfy`), the in-DB RAC diagnostic views, cluster-managed services, TAF /
Application Continuity / FAN, connection & runtime load balancing, the cluster
interconnect / Cache Fusion, OCR & voting disk, SCAN & VIPs, and node eviction /
split-brain. Every `sql/*.sql` and every `srvctl`/`crsctl`/`ocrconfig` construct in
this skill is written to run on BOTH releases; where behaviour differs the wrapper
either branches or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **`crsctl` / `srvctl` / `olsnodes` / `ocrconfig` / `ocrcheck` surfaces are
  version-neutral for everything this skill does.** Every status/query verb in
  `clusterware_diag.*`, `eviction_evidence.*`, `ocr_backup.*`, the instance/service/
  VIP/SCAN wrappers, and the AC/TAF setter runs unchanged on 19c and 23ai. Output
  wording can differ slightly (see below); the scripts parse on stable tokens
  (`is running`, `TCP:<port>`, `YYYY/MM/DD HH:MM:SS`, `is enabled`).
- **All `GV$`/`V$`/`DBA_*` views used are present and behave identically** on both
  releases: `GV$INSTANCE`, `GV$ACTIVE_INSTANCES`, `GV$THREAD`, `GV$ACTIVE_SERVICES`,
  `GV$CLUSTER_INTERCONNECTS`, `GV$CONFIGURED_INTERCONNECTS`,
  `GV$INSTANCE_CACHE_TRANSFER`, `GV$SYSSTAT`, `GV$SYSTEM_EVENT`, `GV$GES_STATISTICS`,
  `GV$INSTANCE_RECOVERY`, `GV$SESSION`, `V$DIAG_ALERT_EXT`, `DBA_SERVICES`,
  `V$PARAMETER`, `V$DATABASE`. `FETCH FIRST n ROWS ONLY` (12c+) is used on both; no
  rownum fallback needed.
- **`DBMS_SERVICE.MODIFY_SERVICE` and its `CLB_GOAL_*` / `GOAL_*` constants are
  unchanged.** `service_set_lb_attrs.sql` runs identically; the RAC-preferred path
  for cluster-managed services remains `srvctl modify service`.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects.
- **Reader / Hub-and-leaf node roles & Flex Cluster:** the optional Flex/Reader-node
  topology (introduced 12.2) persists into 19c and 23ai. The diagnostics here are
  role-agnostic (they read `GV$INSTANCE`/`olsnodes`), so no branch is required.

## Grid Infrastructure / Clusterware tools

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `crsctl check crs / check cluster / status resource -t [-init]`, `query crs activeversion / softwareversion`, `query css votedisk` | Supported | Supported | Same read-only verbs in `clusterware_diag.*` / `eviction_evidence.*`; a missing/erroring command is recorded and the run continues. |
| `srvctl status/config database\|service\|scan\|scan_listener\|nodeapps\|asm\|vip` | Supported | Supported | Identical surface used across the instance/service/VIP/SCAN wrappers. |
| `olsnodes -n -i -s -t` | Supported | Supported | Same membership snapshot. |
| `ocrconfig -showbackup [manual]`, `ocrconfig -manualbackup`, `ocrcheck` | Supported | Supported | Identical; `-manualbackup` is root-only on both. Idempotency parses the `YYYY/MM/DD HH:MM:SS` token from `-showbackup`, stable across releases. |
| `cluvfy comp healthcheck -collect cluster -bestpractice` | Supported | Supported (best-practice rule set updated) | Run only if present; purely advisory, never gates a run. Rule content differs but the invocation does not. |
| GI active/software version string | `19.x.x.x.x` | `23.x.x.x.x` | `crsctl query crs activeversion` reported as-is; no parse depends on the value. |
| ADR trace layout `$GRID_BASE/diag/crs/<host>/crs/trace/{ocssd,crsd,cssdagent,cssdmonitor,ohasd,alert}.{log,trc}` | ADR layout | Same ADR layout | `eviction_evidence.*` collects the same tree on both; falls back to legacy `crsdata/.../cvutrace.log.0` if present. |

## RAC services, TAF & Application Continuity

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `srvctl add/modify/remove/start/stop/relocate service` placement (`-preferred`/`-available`/`-cardinality`) | Supported | Supported | Same builder in `rac_service.*`; admin- and policy-managed both handled. |
| Application Continuity attrs: `-failovertype TRANSACTION -commit_outcome TRUE -failover_restore AUTO -replay_init_time -retention -session_state -drain_timeout -stopoption -notification` | Supported | Supported (finer drain / session-state controls added) | `configure_service_ac.sh set-ac` sets the common, both-release-valid set; 23ai keeps `-failover_restore AUTO` and adds extra drain knobs (use the runbook to opt into 23ai-only attributes). |
| Classic SELECT TAF: `-failovertype SELECT -failovermethod BASIC -failoverretry -failoverdelay` | Supported | Supported | Same `set-taf` path. |
| `DBA_SERVICES` HA columns (`failover_type`, `failover_method`, `commit_outcome`, `replay_initiation_timeout`, `failover_restore`, `drain_timeout`, `session_state_consistency`, `aq_ha_notifications`) | Present | Present | Same `services_taf_status.sql`; no branch. |
| FAN / ONS / Fast Connection Failover; AC needs `FAILOVER_TYPE=TRANSACTION` + FAN-aware replay-capable client (UCP / JDBC-replay / OCI) | Supported | Supported (transparent AC / broader auto-replay coverage; ACchk tooling) | Server-side attribute set is the same on both; client wiring and any 23ai transparent-AC enablement are documented in runbook `#app-continuity`. |
| TAF/AC are largely superseded by AC for OLTP | Both available | AC preferred; SELECT TAF still supported | Skill offers both; default guidance favours AC for transactional workloads. |

## Connection / runtime load balancing & interconnect

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `remote_listener` → SCAN for server-side CLB; `CLB_GOAL` (LONG/SHORT), `GOAL` (NONE/SERVICE_TIME/THROUGHPUT) | Supported | Supported | `load_balancing_check.sql` reads the same params/columns; `service_set_lb_attrs.sql` sets via `DBMS_SERVICE`. |
| `DBMS_SERVICE.MODIFY_SERVICE` + `CLB_GOAL_LONG/SHORT`, `GOAL_NONE/SERVICE_TIME/THROUGHPUT` constants | Present | Present | Same mapping; no branch. RAC-preferred path remains `srvctl modify service -clbgoal/-rlbgoal/-notification`. |
| Cache Fusion / GCS-GES views and `gc *` statistics & wait events (`gc cr/current block receive time`, `gc blocks lost`, `gc cr request`) | Present | Present | `interconnect_health.sql` uses identical names; thresholds (>15 ms avg receive, rising lost blocks) are operational, not version-specific. |
| Private interconnect / HAIP (Redundant Interconnect Usage) | Supported | Supported | Diagnostics read `GV$CLUSTER_INTERCONNECTS`; changing the private NIC/HAIP is T3 `#interconnect-tuning` on both. |
| `GV$GES_STATISTICS` reconfiguration / remaster counters (eviction RCA) | Present | Present | Same `eviction_forensics.sql` query. |

## OCR / voting disk, SCAN & VIP

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| OCR & voting files in ASM; `ocrconfig`/`ocrcheck`/`crsctl query css votedisk` | Supported | Supported | Same read/backup surface. OCR/voting **restore/replace** is T3 `#ocr-voting` on both. |
| SCAN (3 VIPs via DNS/GNS) + SCAN listeners; `srvctl modify scan_listener -p TCP:<port>` then bounce | Supported | Supported | `vip_scan_config.sh scan-modify-port` parses `TCP:<port>`; identical. Changing the SCAN **name/VIP set** is T3 `#vip-scan-structural`. |
| Node VIP start/stop/relocate | Supported | Supported | Same `srvctl` verbs; adding a NEW node VIP is T3. |

## Deprecations / desupport relevant to RAC / HA (19c → 23ai)

- **non-CDB architecture: desupported in 23ai.** All work targets the container
  `dba_ai_conn` selects; no script assumes non-CDB.
- **Classic SELECT/SESSION TAF is legacy in favour of Application Continuity** for
  transactional workloads; both remain supported. The skill exposes both but
  recommends AC.
- **No deprecated `GV$`/`V$`/`DBA_*` views or removed parameters** from the 19c→23ai
  jump are used; all queries target objects present in both.
- Output-wording changes in `crsctl`/`srvctl`/`ocrconfig` between releases are
  absorbed by parsing on stable tokens, never on full-line text.

## General

- All `GV$`/`V$`/`DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here
  are present and behave identically on both releases.
- Grid Infrastructure must be at a release compatible with the database it manages;
  in a mixed estate keep GI at the highest release present (environment
  prerequisite, not a script behaviour).
- Any future per-version branch should be added to the relevant wrapper/SQL and noted
  here, per `_common/references/conventions.md` section 11.
