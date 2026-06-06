# Version notes — Monitoring & Alerting (Oracle 19c vs 23ai)

Per `_common/references/conventions.md` section 11, this file records every 19c-vs-23ai
behavioural delta the SQL/scripts in this skill rely on. All SQL/RMAN here must run on
BOTH editions; where a construct differs it is branched in SQL or documented below.

Ground truth: Enterprise Edition, 19c and 23ai, single_instance + Data Guard, on-prem.

---

## 1. Multitenant / CDB-only — affects `db_instance_status.sql`, `sql/*` using `v$pdbs`

| Aspect | 19c | 23ai |
|--------|-----|------|
| non-CDB architecture | Still supported (deprecated). A non-CDB has no `v$pdbs` rows. | **Desupported.** Every database is a CDB; `v$pdbs` always has at least PDB$SEED + one PDB. |
| `v$pdbs` availability | Present on a CDB; **empty/zero rows on a non-CDB** (not an error — count is just 0). | Always populated. |
| `CON_ID` columns | Present (multitenant since 12c). | Present. |

Implication for monitoring: `db_instance_status.sql` queries `v$pdbs` unconditionally.
On a 19c **non-CDB** this returns zero rows, so `pdbs_not_open=0` — correct, not a fault.
On 23ai the query always sees real PDBs. No branch needed; the COUNT-based KEYVAL is
safe on both. Do not treat "0 PDBs" on 19c as an error.

## 2. Audit mode — affects `failed_logins.sql`

| Aspect | 19c | 23ai |
|--------|-----|------|
| Default audit | **Mixed-mode** by default (traditional + unified can coexist); pure unified only after explicit migration. | **Pure unified audit.** Traditional audit (`AUDIT_TRAIL` init param, `DBA_AUDIT_SESSION`) is desupported. |
| `UNIFIED_AUDIT_TRAIL` | Populated when unified policies are enabled (e.g. `ORA_LOGON_FAILURES` predefined policy). | Always the source of truth. |
| `DBA_AUDIT_SESSION` (traditional) | May contain rows if traditional audit is still in use. | View may exist for compatibility but is **empty / not maintained**. |

Implication: `failed_logins.sql` queries `UNIFIED_AUDIT_TRAIL` first and `DBA_AUDIT_SESSION`
as a fallback, each wrapped in its own `EXCEPTION WHEN OTHERS` block that emits
`KEYVAL ...=NA` instead of aborting when a trail is unavailable. This is why the unified
block is primary (correct for both 19c-with-policies and 23ai) and the traditional block
degrades gracefully to `NA` on 23ai. Ensure the `ORA_LOGON_FAILURES` unified policy (or an
equivalent) is enabled, otherwise `failed_logins_unified` may legitimately be 0.

## 3. Scheduler / autotask views — affects `scheduler_job_failures.sql`

| Aspect | 19c | 23ai |
|--------|-----|------|
| `DBA_SCHEDULER_JOB_RUN_DETAILS` | Present. | Present, same columns used here (`status`, `actual_start_date`, `error#`). |
| Autotask (`DBA_AUTOTASK_*`) | Present. | Present; new autotasks may appear but the columns queried are stable. |
| `CON_ID` scoping | In a CDB the views are container-scoped (`CDB_*` for the root view). | Same; always a CDB. |

No syntax branch required. When run from the CDB root vs a PDB the row set differs by
container — expected, not a delta to code around.

## 4. Data Guard views — affects `dataguard_lag.sql`, `check_dataguard_lag.*`

`V$DATAGUARD_STATS`, `V$MANAGED_STANDBY`, `V$ARCHIVE_DEST_STATUS`, `V$ARCHIVED_LOG`,
`V$DATABASE` are unchanged in shape between 19c and 23ai for the columns used here. The
apply/transport-lag interval parsing via `TO_DSINTERVAL` is identical on both. No branch.
Deep diagnosis / role transition commands differ only in optional DG broker syntax niceties;
those live in `references/runbooks.md#dg-lag-deep` with the exact per-version commands.

## 5. RAC / clusterware — affects `rac_instance_status.sql`, `rac_monitor.*`

In-DB `GV$INSTANCE`, `GV$CLUSTER_INTERCONNECTS`, `GV$SYSTEM_EVENT` are unchanged 19c→23ai.
Host clusterware tooling: `crsctl`/`srvctl` syntax used by `rac_monitor.sh/.ps1`
(`crsctl status resource -t`, `srvctl status database/scan/asm`) is stable across 19c and
23ai Grid Infrastructure. GI for 23ai is 23ai-GI; command surface used here is identical.

## 6. Resource limits, sessions, locks, longops — affects session/blocking/longops checks

`V$RESOURCE_LIMIT`, `V$SESSION` (incl. `BLOCKING_SESSION`, `FINAL_BLOCKING_SESSION`,
`BLOCKING_INSTANCE`), `GV$LOCK`, `GV$SESSION_LONGOPS`, `GV$SQL` are unchanged for the
columns used. No branch required on either edition.

## 7. Alert log access — affects `check_alert_log.*`

| Aspect | 19c | 23ai |
|--------|-----|------|
| ADRCI | Available; `adrci exec="set home ...; show alert -p ..."` is the portable, supported path on both. | Same. Preferred mechanism in the script (works without SQL). |
| `V$DIAG_ALERT_EXT` | Available (exposes the XML alert log). | Available. Used as the in-DB fallback. |
| `X$DBGALERTEXT` | Internal base table behind the view; present on both but undocumented — we use the `V$` view. | Same. |

The script prefers ADRCI on the host and falls back to `V$DIAG_ALERT_EXT` through
`dba_ai_conn` when ADRCI is not reachable. Both are valid on 19c and 23ai.

## 8. Listener — affects `check_listener.*`

`lsnrctl status` / `tnsping` output format is stable across 19c and 23ai. The 23ai listener
may report additional service handlers but the `READY`/`status` parsing used here is
unchanged. No branch.

## 9. Server-Generated Alert thresholds — affects `set_server_alert_threshold.sql`, `server_alert_thresholds.sql`, `monitoring_template_setup.*`

| Aspect | 19c | 23ai |
|--------|-----|------|
| `DBMS_SERVER_ALERT.SET_THRESHOLD` / `GET_THRESHOLD` | Present; same signature (`metrics_id`, `warning_operator`, `warning_value`, `critical_operator`, `critical_value`, `observation_period`, `consecutive_occurrences`, `instance_name`, `object_type`, `object_name`). | Present, same signature. The package and its `OPERATOR_GE` / `OBJECT_TYPE_TABLESPACE` / `OBJECT_TYPE_SYSTEM` constants are unchanged. |
| Metric ids | Numeric metric constants (e.g. `9`=TABLESPACE_PCT_FULL) stable. | Stable; new metrics may exist but ids used here are unchanged. |
| `DBA_THRESHOLDS` / `DBA_OUTSTANDING_ALERTS` / `DBA_ALERT_HISTORY` | Present; columns queried (`metrics_name`, `warning_value`, `critical_value`, `object_type`, `object_name`, `consecutive_occurrences`, `reason`, `creation_time`) stable. | Present, same columns. |
| Container scope | In a CDB, thresholds are set in the container you connect to; `instance_name=>NULL` = all instances. | Same; always a CDB. Set per-PDB by connecting to the PDB via `dba_ai_conn`'s service. |

No syntax branch required. `GET_THRESHOLD` is wrapped in `EXCEPTION WHEN OTHERS` in the setter
so a not-yet-configured metric degrades to "no current value" (then SET applies) rather than
aborting — making the script idempotent and reversible on both editions. OEM *monitoring
templates* / *metric extensions* (`emcli apply_template` / `create_metric_extension`) are an
OEM-version concern, not a DB-version one, and are only previewed here (owned by
enterprise-manager-oem-tooling).
