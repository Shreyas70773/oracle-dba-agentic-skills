# Routine Maintenance - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the routine-maintenance skill - recompiling invalid
objects, ADR trace/log purge, the health-check report, sequence-cache tuning, index
coalesce/rebuild, partition ADD, materialized-view refresh, recyclebin purge, AWR
retention, optimizer stats-history purge, and audit-trail purge. All SQL in this skill
is written to run on BOTH releases; where behaviour differs the wrapper either branches
or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Almost everything here is version-neutral.** `UTL_RECOMP`, `ALTER INDEX
  ... COALESCE / REBUILD ONLINE`, `ALTER TABLE ... ADD PARTITION`, `ALTER SEQUENCE`,
  `DBMS_MVIEW.REFRESH`, `PURGE RECYCLEBIN`, `DBMS_WORKLOAD_REPOSITORY`,
  `DBMS_STATS` history APIs, and `DBMS_AUDIT_MGMT` exist with the same signatures on 19c
  and 23ai. No version branching is needed in the wrappers.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; every task runs
  against whatever container `dba_ai_conn` selects (CDB root or a PDB).
- **Unified Auditing is the path forward.** 19c supports both the mixed-mode legacy
  trail (`AUD$`/`FGA_LOG$`) and Unified Auditing; 23ai is **pure Unified Auditing**
  (legacy/mixed mode is desupported). This skill defaults to `AUDIT_TRAIL_UNIFIED`,
  correct on both, and only touches `AUDIT_TRAIL_AUD_STD`/`_FGA_STD` if you opt in
  (relevant only to 19c databases still carrying legacy trail rows).
- **Reads/writes are primary-only where they mutate.** AWR settings/snapshots and
  audit/stats purges run on the PRIMARY (a physical standby is read-only). The health
  check is read-only and safe on a standby (Active Data Guard) or primary.

## Recompile invalid objects (UTL_RECOMP / utlrp)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `UTL_RECOMP.RECOMP_PARALLEL(threads, schema)` | Supported | Supported | Same call in `recompile_invalid.sql`; this is the engine `utlrp.sql` drives, so no SYSDBA / `@?/rdbms/admin/utlrp.sql` path is needed over `dba_ai_conn`. |
| `DBA_OBJECTS.STATUS='INVALID'` count | Present | Present | Same before/after KEYVAL counts; idempotent (0 INVALID -> no-op). |
| Post-upgrade invalids (after 19c->23ai upgrade / datapatch) | Common | Common | Run this task after AutoUpgrade/`datapatch`; both releases recompile identically. |

## ADR trace / alert / incident purge (adrci)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `adrci` `SET HOME *` / `SET HOMEPATH`, `SHOW HOMES`, `SHOW CONTROL`, `PURGE -age <min> -type TRACE\|CDUMP\|ALERT\|INCIDENT` | Supported | Supported | Same `purge_trace_logs.{sh,ps1}` adrci script for both. Host op (not SQLcl). |
| Default SHORTP/LONGP retention policy | Present | Present | Reported by `SHOW CONTROL` in dry-run; the script never changes the policy, only purges by age. |
| ADR base layout (`diag/rdbms/.../trace`, `.../alert`, `.../incident`, `.../cdump`) | Same | Same | Both wrappers iterate every home (or `--adr-home`). No version branch. |

## Health-check report

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$INSTANCE`, `V$DATABASE`, `DBA_TABLESPACE_USAGE_METRICS`, `DBA_OBJECTS`, `DBA_RECYCLEBIN`, `DBA_OUTSTANDING_ALERTS`, `V$DATAGUARD_STATS` | Present | Present | `health_check.sql` uses only objects present in both; `FETCH FIRST n ROWS ONLY` (12c+) works on both. |
| `DBA_OUTSTANDING_ALERTS` (server-generated alerts) | Present | Present (server-generated alert framework retained) | Same query; if empty on a given DB it simply returns no rows. |
| Read on a physical standby | Read-only views available (esp. with Active Data Guard) | Same | Health check is safe on a standby; mutation tasks are not. |

## Sequence cache / order

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER SEQUENCE ... CACHE n \| NOCACHE \| ORDER \| NOORDER` | Supported | Supported | Same DDL in `sequence_maintenance.sql`; does not reset NEXTVAL on either. |
| `DBA_SEQUENCES.CACHE_SIZE / ORDER_FLAG` | Present | Present | Same idempotency probe + postcheck. |
| Scalable / session sequences (`SCALE`, `SESSION`) | 18c+; available in 19c | Available | Out of scope for this T2 task (cache/order only); use a runbook if you need to convert a sequence to SCALE/SESSION (it is a definition change). |

## Index coalesce / rebuild (single, non-partitioned)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER INDEX ... COALESCE` | Supported | Supported | Same; fully online, in-place. |
| `ALTER INDEX ... REBUILD ONLINE [PARALLEL n]` | Supported (EE) | Supported (EE) | Always issued ONLINE on both; then `NOPARALLEL` to restore serial DML. |
| Partitioned-index rebuild (`REBUILD PARTITION`) | Supported | Supported | **Refused by this T2 task** on both (structural) -> `runbooks.md#index-structural`. |
| `DBA_INDEXES.STATUS` (VALID/UNUSABLE/N/A) | Present | Present | Same postcheck. |

## Partition maintenance (ADD)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER TABLE ... ADD PARTITION ... VALUES LESS THAN (...)` (RANGE) | Supported | Supported | Same DDL; additive/reversible (DROP the empty partition to reverse). |
| INTERVAL partitioning auto-creates on insert | Supported | Supported | Detected via `DBA_PART_TABLES.INTERVAL`; ADD becomes a no-op on both. |
| SPLIT / MERGE / DROP / EXCHANGE / online MOVE partition | Supported | Supported (23ai broadens online partition DDL) | **All T3** here on both -> `runbooks.md#partition-structural`. 23ai's wider online-DDL options are noted in that runbook but still require human approval. |
| `DBA_PART_TABLES`, `DBA_TAB_PARTITIONS` | Present | Present | Same pre/postchecks. |

## Materialized view refresh

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_MVIEW.REFRESH(list, method, atomic_refresh=>TRUE)` | Supported | Supported | Same call/signature in `mview_refresh.sql`. |
| Methods `F`(fast) `C`(complete) `P`(fast-PCT) `?`(force) | Supported | Supported | Same; default `?` (force) chooses the best available. |
| `DBA_MVIEWS.STALENESS` (FRESH/STALE/UNKNOWN/...) | Present | Present | Same postcheck (accepts FRESH/UNKNOWN/UNUSABLE_IGNORED). |

## AWR retention / snapshot

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_WORKLOAD_REPOSITORY.MODIFY_SNAPSHOT_SETTINGS(retention, interval)` (minutes) | Supported | Supported | Same call; retention passed as days*24*60. Diagnostic Pack required on both. |
| `DBMS_WORKLOAD_REPOSITORY.CREATE_SNAPSHOT()` | Supported | Supported | Same additive snapshot. |
| `DBA_HIST_WR_CONTROL` (retention/snap_interval) | Present | Present | Same idempotency probe + postcheck (`EXTRACT(DAY FROM retention)`). |
| Multitenant: AWR scope | CDB-level by default; PDB-level AWR optional (`AWR_PDB_*`) | Same; 23ai CDB-only | Wrapper acts against the connected container; for PDB-level AWR use the matching `_PDB_` API in a runbook. |
| Standby: AWR is read from the primary | True | True | Run settings/snapshot on the PRIMARY only. |

## Optimizer stats-history purge

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_STATS.GET_STATS_HISTORY_RETENTION` / `ALTER_STATS_HISTORY_RETENTION` / `GET_STATS_HISTORY_AVAILABILITY` / `PURGE_STATS(before_timestamp)` | Supported | Supported | Same calls in `stats_history_purge.sql`; never purges inside the retention window. |
| Automatic SMON purge of `WRI$_OPTSTAT_*` | Present | Present | This task only manages policy / catches up when SMON falls behind. |
| Default history retention (31 days) | Default 31 | Default 31 | Same default; `--retention-days` overrides. |

## Audit-trail purge (DBMS_AUDIT_MGMT)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_AUDIT_MGMT.SET_LAST_ARCHIVE_TIMESTAMP` + `CLEAN_AUDIT_TRAIL(use_last_arch_timestamp=>TRUE)` | Supported | Supported | Same bounded purge in `audit_trail_purge.sql`; cannot delete audit newer than the cutoff. |
| `AUDIT_TRAIL_UNIFIED` constant + `UNIFIED_AUDIT_TRAIL` view | Present | Present | Default trail type; correct on both. |
| Legacy `AUDIT_TRAIL_AUD_STD` / `AUDIT_TRAIL_FGA_STD` (`AUD$` / `FGA_LOG$`) | Present (mixed-mode still possible) | **Pure Unified Auditing; legacy/mixed mode desupported** | Opt-in only via `--trail-type`; only meaningful on a 19c DB still holding legacy-trail rows. On 23ai these trails are normally empty/absent. |
| Unified audit write mode (queued/immediate) | `IMMEDIATE`/`QUEUED` tunable | Same tunables; Unified is the only mode | Purge behaviour identical; flush considerations are an operator note, not a script branch. |

## Deprecations / desupport relevant to routine maintenance (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No task assumes non-CDB.
- **Legacy / mixed-mode auditing: desupported in 23ai** (pure Unified Auditing). Default
  `AUDIT_TRAIL_UNIFIED` is correct on both; legacy trail types apply to 19c only.
- **Traditional `exp`/`imp`, deprecated `DBMS_JOB`** etc. are not used by this skill.
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c->23ai jump are
  used here; every query targets objects present in both releases.

## General

- All `V$` / `DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here are
  present and behave identically on both releases.
- Structural operations (`runbooks.md#partition-structural`, `#index-structural`,
  `#segment-reorg`) are T3 on BOTH releases; per-version online-DDL improvements in 23ai
  are flagged inline in the runbook but never change the tier.
- Any future per-version branch should be added to the relevant wrapper and noted here,
  per `_common/references/conventions.md` section 11.
