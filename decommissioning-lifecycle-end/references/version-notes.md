# Decommissioning & Lifecycle End - version notes (19c vs 23ai)

Scope: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)** Enterprise
Edition that matter to the decommissioning / lifecycle-end skill - final backup,
orderly shutdown/park, schema cleanup (quarantine), license/inventory reclamation,
data archival & retention compliance, and secure data destruction. All SQL / RMAN /
Data Pump in this skill is written to run on BOTH releases; where behaviour differs
the wrapper branches or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Final backup (RMAN KEEP archival)** is version-neutral: `BACKUP ... KEEP UNTIL
  TIME / KEEP FOREVER ... TAG ... DATABASE PLUS ARCHIVELOG` runs unchanged on 19c
  and 23ai. `KEEP FOREVER` still requires a recovery catalog on both.
- **Orderly shutdown / park** (`SHUTDOWN IMMEDIATE`, `srvctl stop/disable database`)
  is identical on both releases; reversible via `STARTUP` / `srvctl start database`.
- **Schema quarantine** (`ALTER USER ... ACCOUNT LOCK PASSWORD EXPIRE`,
  `DBA_USERS.oracle_maintained`, `DBMS_ASSERT.ENQUOTE_NAME`) is unchanged across both.
- **License / feature evidence** views (`DBA_FEATURE_USAGE_STATISTICS`, `V$OPTION`,
  `V$LICENSE`, `V$PDBS`) are present in both; the **catalog of tracked features grows
  in 23ai** (new options report new rows). Treat the report as a per-release snapshot.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. A retired 23ai DB is always a CDB.
- **TDE crypto-erase** (destroy the master key to render encrypted data unrecoverable)
  works on both; 23ai keeps `ADMINISTER KEY MANAGEMENT` semantics and adds operational
  conveniences but the destruction logic is the same.

(Detailed per-task tables follow.)

## Final backup before decommission (`scripts/final_backup.{sh,ps1}`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `BACKUP AS [COMPRESSED] BACKUPSET KEEP UNTIL TIME / KEEP FOREVER TAG '...' DATABASE PLUS ARCHIVELOG` | Supported | Supported | Same RMAN script; no branch. |
| `KEEP FOREVER` requires a recovery catalog (cannot rely on the controlfile) | True | True | Wrapper rejects KEEP FOREVER without `--catalog`/`-Catalog`. |
| `KEEP ... ` exempts the backup from the normal retention policy (archival backup) | True | True | Identical semantics on both. |
| `V$RMAN_BACKUP_JOB_DETAILS` (`input_type` IN 'DB FULL'/'DB INCR', `status`, `end_time`), `V$BACKUP_PIECE.tag`, `V$BACKUP_DATAFILE` | Present | Present | Idempotency + postcheck (`final_backup_verify.sql`) identical. |
| Controlfile / spfile autobackup (`%F`) captured with the backup | Supported | Supported | Identical. |
| Basic compression (`AS COMPRESSED BACKUPSET`, license-safe) vs LOW/MEDIUM/HIGH (ACO) | Same rule | Same rule | Wrapper offers Basic compression only; ACO levels are an operator choice elsewhere. |

## Database shutdown / park (`scripts/park_database.{sh,ps1}`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `SHUTDOWN IMMEDIATE` (SYSDBA, local OS auth) | Supported | Supported | Same; reversible via `STARTUP`. |
| `srvctl stop database -o immediate` / `srvctl disable database` (Grid) | Supported | Supported | Same flags; `-db <unique_name>`. |
| `V$INSTANCE.status` / `V$DATABASE.{open_mode,database_role}` / `V$ARCHIVE_DEST` (DG-awareness precheck) | Present | Present | `shutdown_readiness.sql` identical. |
| Data Guard role-transition awareness before stopping a PRIMARY | Same caution | Same caution | Precheck fails closed for PRIMARY + valid standbys + busy; defer role transitions to the HA/Data Guard skill. |
| `STARTUP RESTRICT` for drain (operator option) | Supported | Supported | Mentioned in runbook; not auto-applied. |

## Schema / object cleanup (`scripts/schema_cleanup.{sh,ps1}` + `sql/schema_quarantine*.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER USER <u> ACCOUNT LOCK` / `PASSWORD EXPIRE` (reversible quarantine) | Supported | Supported | Same; reverse with `ACCOUNT UNLOCK`. |
| `DBA_USERS.oracle_maintained` (guard against locking dictionary accounts) | Present (12.2+) | Present | Wrapper + SQL refuse `oracle_maintained='Y'`. |
| `DBMS_ASSERT.ENQUOTE_NAME` (SQL-injection-safe DDL identifier) | Present | Present | Used identically. |
| `DROP USER ... CASCADE` (IRREVERSIBLE) | Supported | Supported | T3 in BOTH; never issued by the T2 script -> `runbooks.md#schema-drop`. |
| Default-tablespace / quota cleanup nuances | Same | Same | Out of scope for quarantine; covered in the drop runbook. |

## License / inventory reclamation (`scripts/license_inventory.{sh,ps1}` + `sql/license_usage_report.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBA_FEATURE_USAGE_STATISTICS` (detected_usages, currently_used, last_usage_date) | Present | Present; **more features tracked** (new 23ai options add rows) | Report is a per-release snapshot; no branch, but expect new rows on 23ai. |
| `V$OPTION` option list (Partitioning, Advanced Compression, Multitenant, Database Vault, ...) | Present | Present; **new option names** appear for 23ai-only features | The IN-list is a curated subset; unknown 23ai options simply don't match - extend the list if you license new options. |
| `V$LICENSE.sessions_highwater`, `V$OSSTAT NUM_CPUS`, `cpu_count` | Present | Present | Identical core/session footprint proxies. |
| `V$PDBS` (Multitenant footprint drives licensing) | Present | Present (CDB-only architecture) | `pdb_count` from `con_id>2`; same query. |
| Diagnostics/Tuning Pack usage flagged via feature stats | Same | Same | Surfaced in the feature report; reconcile against entitlements during reclaim. |

## Data archival & retention compliance (`scripts/archive_export.{sh,ps1}`, `scripts/checks/retention_compliance.{sh,ps1}`, `sql/retention_compliance_report.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Data Pump export (`FULL`/`SCHEMAS`, `FLASHBACK_TIME`, `COMPRESSION`, `PARALLEL`, `REUSE_DUMPFILES`, `LOGTIME=ALL`) | Supported | Supported | Same parfile builder; no branch. |
| Dump forward-compatibility | source-release default | 23ai reads 19c dumps; a 23ai dump is NOT importable into 19c unless `VERSION=` set at export | For an archive that must reload into an older release later, set `VERSION=` manually; this wrapper does not force VERSION (same-or-newer target assumed). |
| 23ai-only datatypes (native BOOLEAN, JSON, VECTOR) in an archive | Not present | Present | A 23ai archive containing these will not load into 19c; flagged here and in the runbook. |
| `DBA_DATAPUMP_JOBS` (postcheck state) | Present | Present | `datapump_job_status.sql` identical. |
| ILM / Heat Map (`DBA_ILMDATAMOVEMENTPOLICIES`, `DBA_ILMOBJECTS`) | Present (EE) | Present (EE) | Read-only report; empty if ILM unused. |
| Flashback Data Archive (`DBA_FLASHBACK_ARCHIVE[_TABLES]`, retention_in_days) | Present | Present | Read-only report; same columns. |
| Retention purge / legal-hold ENFORCEMENT | Manual / governed | Manual / governed | T3 in BOTH -> `runbooks.md#data-archival`; never auto-executed. |

## Secure data destruction (`scripts/checks/destruction_readiness.{sh,ps1}`, `sql/destruction_readiness.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$ENCRYPTION_WALLET` (status, wallet_type, keystore_mode) | Present | Present | Read-only; never prints key material. |
| `V$ENCRYPTED_TABLESPACES` / `DBA_TABLESPACES.encrypted` (crypto-erase viability) | Present | Present | `crypto_erase_viable=YES` only when every permanent TS is encrypted - same logic. |
| TDE master-key destruction (`ADMINISTER KEY MANAGEMENT ...`) as crypto-erase | Supported (SYSKM/SYSDBA) | Supported; same statement family | T3 destruction step in `runbooks.md#secure-destruction`; operator-driven only. |
| `DBA_DATA_FILES` (paths to OS-wipe / shred) | Present | Present | Read-only path inventory. |
| OS-level secure wipe (shred/sdelete/cryptographic erase) | OS, not DB | OS, not DB | Host op; runbook documents Linux + Windows tooling. |

## Deprecations / desupport relevant to decommissioning (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB; all work
  targets the container `dba_ai_conn` selects. A retired 23ai database is a CDB; drop
  a PDB vs the whole CDB accordingly (see `runbooks.md#decommission`).
- **Traditional `exp`/`imp`: long deprecated; use Data Pump.** This skill only uses
  `expdp` for archival; no legacy `exp`/`imp`.
- **DBCA "delete database" (silent) for full removal** is supported on both; the drop
  runbook prefers DBCA-silent over raw `DROP DATABASE` where Grid/oratab integration
  must also be cleaned up.
- No deprecated/removed `V$` / `DBA_*` / `ALL_*` views or parameters from the
  19c->23ai jump are used by this skill; all queries target objects present in both.

## General

- All `V$` / `DBA_*` / `ALL_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting
  used here are present and behave identically on both releases.
- Compression beyond Basic (RMAN) / `METADATA_ONLY` (Data Pump `ALL`) requires the
  Advanced Compression Option on BOTH releases; license-safe defaults are kept.
- Any future per-version branch should be added to the relevant wrapper and noted
  here, per `_common/references/conventions.md` section 11.
