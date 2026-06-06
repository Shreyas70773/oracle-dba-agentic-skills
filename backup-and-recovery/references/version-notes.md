# Backup & Recovery - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the backup-and-recovery skill — RMAN backup &
CONFIGURE, control-file/spfile autobackup, backup verification / validation /
crosscheck / recovery catalog, Data Pump, guaranteed restore points & flashback,
and recovery (RMAN restore/recover, PITR/TSPITR, block, cross-platform). All
SQL / RMAN / Data Pump in this skill is written to run on BOTH releases; where
behaviour differs the wrapper either branches or the operator follows the
per-version note below. Per `_common/references/conventions.md` section 11, record
any new per-version branch here.

## At-a-glance summary

- **RMAN commands are version-neutral.** Every `rman/*.rman` file and every
  CROSSCHECK / VALIDATE / DELETE / RESYNC / REGISTER construct runs unchanged on
  19c and 23ai; no version branching is needed in the backup/verify/catalog family.
- **Control-file / spfile autobackup** (`CONFIGURE CONTROLFILE AUTOBACKUP ON`,
  `%F` format) is identical on both — ON by best practice, captures the spfile too.
- **Data Pump is logical and forward-compatible only** — a 23ai dump will not load
  into 19c unless `VERSION=` was set at export; 23ai-only datatypes (native
  BOOLEAN, JSON, VECTOR) do not exist in 19c.
- **Guaranteed restore points & flashback DDL/views are unchanged** across releases;
  a guaranteed RP needs ARCHIVELOG + FRA but does NOT require FLASHBACK DATABASE ON.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates
  against whatever container `dba_ai_conn` selects. A recovery catalog must be at a
  release >= the highest target it serves.

(Detailed per-family tables follow.)

## Data Pump (expdp / impdp)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Core parfile params (DIRECTORY, DUMPFILE, SCHEMAS, FULL, TABLES, CONTENT, TABLE_EXISTS_ACTION, REMAP_*, PARALLEL, COMPRESSION, FLASHBACK_TIME, LOGTIME, REUSE_DUMPFILES) | Supported | Supported | Same parfile builder for both; no branching needed. |
| `LOGTIME=ALL` (timestamped log lines) | Supported (since 12.2) | Supported | Always emitted. |
| `COMPRESSION=ALL` data+metadata | Needs Advanced Compression Option license | Same licensing rule; default here is `METADATA_ONLY` to stay license-safe | Default `METADATA_ONLY`; operator opts into `ALL` knowingly. |
| Default Data Pump version / dumpfile compatibility | Dumps default to the source release | 23ai can read 19c dumps; a 23ai dump is NOT importable into 19c unless `VERSION=` was set at export | For 19c->23ai upgrade exports, set `VERSION=19` (or the target's compat) manually; this wrapper does not force VERSION, so a same-or-lower target is assumed. Note in the runbook for cross-version moves. |
| `TRANSPORTABLE`, `PARALLEL` for metadata | metadata parallelism limited | 23ai broadens parallel metadata handling | Behaviourally transparent to the wrapper; `--parallel`/`-Parallel` passes through. |
| JSON / new 23ai datatypes (e.g. native BOOLEAN, JSON, vector columns) | Not present | Present; Data Pump handles them natively | Exporting from 23ai and importing into 19c will fail/skip objects using 23ai-only types. Flagged as a cross-version caveat in runbooks. |
| `dba_datapump_jobs` view (status/postcheck) | Available | Available | Postcheck query is identical. |
| `expdp`/`impdp` wallet connect `/@alias` (external password store) | Supported | Supported | Both wrappers use `/@<alias>`; never user/password on argv. |

Key operational note: **Data Pump is logical and forward-compatible, not backward-compatible.**
For exports intended to load into an OLDER release, the export MUST set `VERSION=`
to the target's compatibility. This skill defaults to no VERSION (same-or-newer
target). Cross-version downgrades belong in a runbook.

## Guaranteed restore points

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE RESTORE POINT ... GUARANTEE FLASHBACK DATABASE` | Supported | Supported | Same DDL in `restore_point_create.sql`. |
| `V$RESTORE_POINT` columns (NAME, GUARANTEE_FLASHBACK_DATABASE, SCN, STORAGE_SIZE, TIME) | Present | Present | Same list/postcheck queries. |
| Preconditions: ARCHIVELOG + configured FRA (`db_recovery_file_dest`) | Required | Required | Precheck verifies ARCHIVELOG (+FRA param) on both. |
| FLASHBACK DATABASE need NOT be ON for a *guaranteed* RP | True | True | Precheck does not require flashback to be ON, only ARCHIVELOG + FRA. |
| Multitenant: restore point scope | PDB-level restore points exist in 19c multitenant | 23ai is CDB-only (non-CDB desupported); PDB and CDB restore points behave as in 19c+ | Wrapper creates a restore point against the connected container (whatever `dba_ai_conn` points at). For PDB vs CDB scope decisions, document in the runbook. |
| Dropping a guaranteed RP frees pinned flashback space (irreversible window loss) | True | True | Both wrappers gate drop behind `--execute` + explicit confirm flag and print a loud warning. |

## Backup verification, validation & catalog maintenance

Scope: deltas for the verification/validation/crosscheck/catalog task family
(`scripts/checks/check_backup_status.{sh,ps1}`, `scripts/validate_backup.{sh,ps1}`,
`scripts/crosscheck_delete.{sh,ps1}`, `scripts/catalog_maintenance.{sh,ps1}`,
`sql/backup_status.sql`, `sql/catalog_status.sql`). All run on 19c and 23ai EE.

### Monitoring / status views

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$RMAN_BACKUP_JOB_DETAILS`, `V$RMAN_STATUS` | Present | Present | Same `backup_status.sql`; no branch. |
| `V$BACKUP_DATAFILE`, `V$BACKUP_REDOLOG`, `V$RECOVERY_AREA_USAGE`, `V$RECOVERY_FILE_DEST` | Present | Present | Same queries/columns used. |
| `time_taken_display` / `input_type` / `status` columns | Present | Present | Same parse. |
| `FETCH FIRST n ROWS ONLY` row-limit syntax | Supported (12c+) | Supported | Used in both; no rownum fallback needed. |
| `V$DATABASE_BLOCK_CORRUPTION` (validate postcheck) | Present | Present | Same empty-set postcheck after VALIDATE. |

### RMAN validation / crosscheck / delete

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `RESTORE ... VALIDATE`, `VALIDATE BACKUPSET`, `VALIDATE [CHECK LOGICAL] BACKUP` | Supported | Supported | Identical command builder for both. |
| `CROSSCHECK BACKUP/COPY/ARCHIVELOG`, `REPORT/DELETE OBSOLETE`, `DELETE [NOPROMPT] EXPIRED` | Supported | Supported | Same; retention selectors (`REDUNDANCY n` / `RECOVERY WINDOW OF n DAYS`) behave identically. |
| `DELETE FORCE` | Supported | Supported | T3 in BOTH; refused by the T2 script and pushed to runbook `#delete-force`. |
| "no obsolete backups found" / EXPIRED idempotency strings in RMAN output | Same wording | Same wording | Idempotency/no-op detection regex works on both. |

### Recovery catalog

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `RESYNC CATALOG`, `REGISTER DATABASE`, `CREATE CATALOG`, `UNREGISTER`, `DROP CATALOG` | Supported | Supported | `RESYNC`/`REGISTER` are the T2 path; `CREATE`/`UNREGISTER`/`DROP` are T3 runbook-only (`#create-catalog`, `#drop-catalog`). |
| `RMAN-20001` ("database not found in recovery catalog") on RESYNC of an unregistered DB | Same | Same | Used to make `REGISTER` idempotent (detect-then-register). |
| Catalog schema must be same-or-newer release than the highest target it serves | True | True (a 23ai catalog can serve 19c targets; a 19c catalog cannot serve a 23ai target) | Operational note only; this skill does not create the catalog (that is `#create-catalog`). Use a catalog at the highest release in the estate. |
| `RC_*` catalog views (deep catalog reporting) | Present in catalog schema | Present | This skill reports target-side via `dba_ai_conn`; deep `RC_*` reporting runs from the catalog connection inside `catalog_maintenance` only. |

## RMAN backup operations & configuration

Scope: the RMAN backup/CONFIGURE task family
(`scripts/rman_full_backup.{sh,ps1}`, `scripts/rman_incremental_backup.{sh,ps1}`,
`scripts/rman_archivelog_backup.{sh,ps1}`, `scripts/configure_rman.{sh,ps1}`,
command files `rman/full.rman`, `rman/incr.rman`, `rman/arch.rman`,
`rman/configure.rman`). Retention/expiry is owned by `scripts/crosscheck_delete.{sh,ps1}`
(see the verification/catalog section above), not a separate retention script. All
run UNCHANGED on 19c and 23ai EE.

### Backup / CONFIGURE command compatibility

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `BACKUP [AS BACKUP SET] INCREMENTAL LEVEL 0\|1 DATABASE PLUS ARCHIVELOG` | Supported | Supported | Same `full.rman` / `incr.rman`; no branch. |
| `BACKUP INCREMENTAL LEVEL 1 FOR RECOVER OF COPY` + `RECOVER COPY OF DATABASE` (incrementally-updated) | Supported | Supported | Same IUB branch in `incr.rman`; selected via `--iub`. |
| `BACKUP ARCHIVELOG ALL NOT BACKED UP n TIMES` / `DELETE ... ARCHIVELOG ... BACKED UP n TIMES` | Supported | Supported | Same `arch.rman`; `--delete-input` honoured. |
| `CONFIGURE RETENTION POLICY` (`RECOVERY WINDOW`/`REDUNDANCY`), `... PARALLELISM`, `... DEVICE TYPE`, `BACKUP OPTIMIZATION` | Supported | Supported | Same `configure.rman`; values templated by env. |
| `CONFIGURE CONTROLFILE AUTOBACKUP ON` + `... FORMAT ... '%F'` (also captures spfile) | Supported | Supported | Identical; no branch. |
| `CONFIGURE COMPRESSION ALGORITHM 'BASIC\|LOW\|MEDIUM\|HIGH'` | Supported | Supported | Non-BASIC requires ACO on BOTH; default `MEDIUM`, set `ODB_COMPRESS=BASIC` if unlicensed. |
| `CONFIGURE ENCRYPTION FOR DATABASE ON` + `ALGORITHM 'AES256'` (TDE-wallet transparent) | Supported | Supported | Keystore-driven on both; no key material in files. 23ai keeps `ADMINISTER KEY MANAGEMENT` semantics. |
| `CONFIGURE ARCHIVELOG DELETION POLICY TO APPLIED ON ALL STANDBY ...` (Data Guard) | Supported | Supported | Rendered when `ODB_TOPOLOGY=data_guard`. |
| Block Change Tracking (speeds level-1) | EE optional | EE optional | Not required by precheck; pure speed-up. Enable separately. |
| `v$rman_backup_job_details` (`input_type` IN 'DB FULL'/'DB INCR', `status`, `end_time`), `v$archived_log` (`backup_count`,`deleted`,`status`,`dest_id`), `v$database.log_mode` | Present | Present | Idempotency + pre/postchecks identical; no branch. |
| RMAN no-op on re-applying identical `CONFIGURE` values | True | True | Underpins `configure_rman` idempotency (diff via `SHOW ALL`). |
| `LIST FAILURE ALL` (Data Recovery Advisor / DRA) in `full.rman` | Supported on single-instance PRIMARY | Same | DRA is **single-instance-primary only**: it is NOT supported against a Data Guard physical standby (and DRA is not RAC-aware in the same way). It is purely **informational/advisory** here and never gates the backup. `rman_full_backup.*` COMMENTS OUT the `LIST FAILURE ALL;` line (DRA-LINE marker block) when run with `--standby`, so an offloaded standby backup is never failed by the advisory command. On a primary it runs unchanged on both releases. |

Operational notes:
- Data Guard offload: run the backup wrappers with `--standby` on the physical
  standby host; the `rman/*.rman` files are unchanged. EE feature on both releases.
- Recovery catalog (`ODB_RMAN_CATALOG=@alias`): the catalog schema must be at a
  release >= the highest target it serves (a 23ai target needs a 23ai-or-later
  catalog). Environment prerequisite, not a script behaviour.

## Recovery & flashback (Tier-3 runbooks)

Scope: deltas the operator should know when following `references/runbooks.md`
(`#pitr`, `#table-recover`, `#media-recover`, `#block-recover`, `#tspitr`,
`#dr-restore`, `#xplatform`, `#dr-drill`). These are plan-only/human-driven; the
deltas are flagged inline in the runbook and consolidated here.

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `RESTORE` / `RECOVER DATABASE`, `UNTIL TIME\|SCN\|SEQUENCE`, `OPEN RESETLOGS` | Supported | Supported | Same DB-level PITR/media-recovery syntax; no branch. |
| PDB-level PITR (`RECOVER PLUGGABLE DATABASE ... UNTIL ...`) | Supported (multitenant) | Supported (CDB-only) | 23ai is CDB-only; scope the recovery to the connected container; auxiliary-instance handling unchanged. |
| `RECOVER TABLE ... UNTIL ... AUXILIARY DESTINATION ... [REMAP TABLE]` | Supported (12c+) | Supported | RMAN automates the auxiliary instance on both; `REMAP TABLE` keeps the live table intact. |
| TSPITR (`RECOVER TABLESPACE ... UNTIL ... AUXILIARY DESTINATION`) | Supported (auto-auxiliary) | Supported | Same automated auxiliary flow; rewinds the tablespace set and invalidates older backups. |
| Block media recovery (`RECOVER ... BLOCK` / `CORRUPTION LIST`) from `V$DATABASE_BLOCK_CORRUPTION` | Supported | Supported | Identical; safe corruption lookup via `dba_ai_conn`. |
| Cross-platform `BACKUP ... TO PLATFORM` / `CONVERT` (endianness) | Supported | Supported; reduced read-only downtime for transportable workflows | `V$TRANSPORTABLE_PLATFORM` endianness lookup identical; 23ai improves source read-only window. |
| Data Guard broker `VALIDATE` / `FAILOVER` diagnostics | Supported | Supported (richer validation) | DR section steers to broker FAILOVER; defer role transitions/reinstatement to the HA/Data Guard skill. |

A guaranteed restore point + `FLASHBACK DATABASE TO RESTORE POINT` is the preferred,
fastest rewind on both releases when a guaranteed RP was pinned beforehand (DDL and
`V$RESTORE_POINT`/`V$FLASHBACK_DATABASE_LOG` columns are unchanged). Flashback to a
restore point is itself a T3 recovery.

## Deprecations / desupport relevant to backup & recovery (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB; all work
  targets the container `dba_ai_conn` selects. Backup/restore of a non-CDB only
  applies on 19c.
- **Traditional (`exp`/`imp`) export/import: long deprecated; use Data Pump.** This
  skill only uses `expdp`/`impdp`; no legacy `exp`/`imp`.
- **Recovery catalog floor**: a 19c catalog cannot serve a 23ai target — keep the
  catalog at the highest release in the estate.
- No deprecated `V$` / `DBA_*` / `ALL_*` views or removed parameters from the
  19c->23ai jump are used by this skill; all queries target objects present in both.

## General

- All `V$` / `DBA_*` / `ALL_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting
  used here are present and behave identically on both releases.
- Compression beyond `BASIC` (RMAN) / `METADATA_ONLY` (Data Pump `ALL`) and RMAN
  encryption beyond TDE-transparent require the Advanced Compression / Advanced
  Security options on BOTH releases; license-safe defaults are kept.
- Any future per-version branch should be added to the relevant wrapper and noted
  here, per `_common/references/conventions.md` section 11.
