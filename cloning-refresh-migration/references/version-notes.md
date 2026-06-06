# Cloning, Refresh & Migration - version notes (19c vs 23ai)

Scope: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)** Enterprise
Edition that matter to this domain — PDB clone/refreshable clone, RMAN DUPLICATE,
snapshot/storage clone (hot-backup mode), Data Pump schema refresh, transportable
tablespaces (TTS) and cross-platform TTS (XTTS) + endian conversion, ZDM, heterogeneous
gateway migration, and non-prod data masking. Every SQL/RMAN/Data Pump/`zdmcli`
construct in this skill is written to run on BOTH releases; where behaviour differs the
wrapper branches or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **non-CDB is desupported in 23ai.** This entire domain is multitenant-first. Cloning,
  refresh, and most migration paths operate on PDBs / a CDB; the skill never assumes
  non-CDB and targets whatever container `dba_ai_conn` selects. non-CDB-specific advice
  applies only on 19c.
- **PDB hot clone, remote-over-DB-link clone, and refreshable clone are EE features on
  both releases**; the `CREATE PLUGGABLE DATABASE ... FROM ... REFRESH MODE ...` syntax in
  `sql/pdb_clone.sql` / `sql/pdb_refresh.sql` is identical on 19c and 23ai.
- **Data Pump is logical and forward-compatible only** — a 23ai dump will not load into
  19c unless `VERSION=` was set at export; 23ai-only datatypes (native BOOLEAN, JSON,
  VECTOR) do not exist in 19c. The schema-refresh wrapper does not force `VERSION` (assumes
  same-or-newer target); cross-version downgrades belong in a runbook.
- **Transportable-tablespace dictionary objects are stable** across both — `DBMS_TTS`,
  `TRANSPORT_SET_VIOLATIONS`, `V$TRANSPORTABLE_PLATFORM` behave identically; endian rules
  are unchanged. 23ai reduces the read-only window for cross-platform transport.
- **`zdmcli ... -eval`** semantics are version-neutral; ZDM itself supports both source
  releases. ZDM real cutover stays T3.

## PDB clone, refreshable clone & drop

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE PLUGGABLE DATABASE <t> FROM <s>[@dblink] [FILE_NAME_CONVERT=...]` (hot/local/remote clone) | Supported (EE) | Supported (EE) | Same DDL in `sql/pdb_clone.sql`; no branch. |
| `... REFRESH MODE MANUAL` / `REFRESH MODE EVERY n MINUTES` (refreshable clone) | Supported | Supported | Same; `--refresh-mode` selects it. Refreshable clone left MOUNTED on both. |
| `ALTER PLUGGABLE DATABASE <t> REFRESH` (advance to source) | Supported | Supported | `sql/pdb_refresh.sql` close->refresh->leave MOUNTED on both. |
| ORA-65261 (not a refreshable PDB) on REFRESH | Same | Same | Treated as no-op (refresh_mode NONE) by `sql/pdb_refresh.sql`. |
| ORA-65020 (PDB already closed) during refresh close | Same | Same | Caught and ignored on both. |
| `DBA_PDBS.refresh_mode`, `V$PDBS.open_mode/restricted` | Present | Present | Same pre/postcheck queries (`sql/pdb_clone_status.sql`). |
| `DROP PLUGGABLE DATABASE <t> INCLUDING DATAFILES` (clone teardown/rollback) | Supported | Supported | Identical; T3 + name-pattern safety guard in `sql/pdb_drop.sql`. |
| Local UNDO / `enable_pluggable_database` defaults | Multitenant optional; non-CDB allowed | CDB-only (non-CDB desupported) | Clone/refresh always container-scoped; no non-CDB path on 23ai. |

## RMAN DUPLICATE (database clone, Tier-3)

| Aspect | 19c | 23ai | Note for the runbook (#clone-db) |
|--------|-----|------|----------------------------------|
| `DUPLICATE DATABASE ... FROM ACTIVE DATABASE` / backup-based duplicate + recovery | Supported | Supported | ARCHIVELOG-mode source gate is identical (`sql/clone_db_precheck.sql` exit 3 otherwise). |
| Auxiliary-instance handling, `DB_FILE_NAME_CONVERT`/`LOG_FILE_NAME_CONVERT`, `SET NEWNAME` | Supported | Supported | Same DUPLICATE form; multitenant DUPLICATE clones the CDB (or PDB subset). |
| Multitenant DUPLICATE scope (`PLUGGABLE DATABASE` clause) | Multitenant | CDB-only | `sql/clone_db_precheck.sql` reports `cdb` + `v$pdbs` so the runbook templates the right form; on 23ai always CDB. |
| `V$RMAN_BACKUP_JOB_DETAILS`, `V$DATABASE`, `V$DATAFILE/TEMPFILE/LOG` | Present | Present | Same precheck queries; no branch. |

## Snapshot / storage-based clone

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER DATABASE BEGIN/END BACKUP` (application-consistent online snapshot) | Supported | Supported | Same orchestration in `scripts/snapshot_clone.sh`; END always runs. |
| `V$BACKUP.status` (ACTIVE = in hot-backup), `V$DATAFILE.status` | Present | Present | Same idempotency + readiness gate (`sql/snapshot_clone_readiness.sql`). |
| `controlfile_type`, `force_logging`, `V$PDBS` readiness facts | Present | Present | Same report; PDB scope listed on both (mandatory on 23ai). |
| Mount/rename/OPEN RESETLOGS the snapshot as a new DB | Supported | Supported (CDB-only) | T3 runbook (`#snapshot-clone`); on 23ai the mounted clone is a CDB. |

## Data Pump schema refresh (impdp)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Core parfile params (DIRECTORY, DUMPFILE %U, SCHEMAS, REMAP_SCHEMA, REMAP_TABLESPACE, TABLE_EXISTS_ACTION, PARALLEL, JOB_NAME, LOGTIME=ALL) | Supported | Supported | Same parfile builder in `scripts/schema_refresh.sh`; no branch. |
| `impdp /@<alias>` (external password store) | Supported | Supported | Wallet alias only; never user/password on argv, on both. |
| Dump compatibility direction | Source-release default | 23ai reads 19c dumps; a 23ai dump is NOT importable into 19c unless `VERSION=` set at export | Wrapper assumes same-or-newer target (no forced VERSION). 19c<-23ai downgrade refresh: set `VERSION=` at the export step; document in `#mask`/refresh runbook. |
| 23ai-only datatypes in the dump (native BOOLEAN, JSON, VECTOR) | Not present | Present | A 23ai->19c refresh will fail/skip objects using these types; cross-version caveat. |
| `DBA_DATAPUMP_JOBS` (state/postcheck), master-table drop on clean import | Present / drops | Present / drops | Same postcheck (`sql/datapump_job_status.sql`); COMPLETED-or-absent both pass. |
| ORA-39082 (object created with compilation warnings) | Same | Same | impdp rc=5 ("completed with warnings") treated as proceed-to-postcheck on both. |

## Transportable tablespaces (TTS) & cross-platform (XTTS) + endian

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_TTS.TRANSPORT_SET_CHECK` + `TRANSPORT_SET_VIOLATIONS` (self-containment) | Supported | Supported | Same check in `sql/tts_check_transport_set.sql` / `sql/xtts_transport_check.sql`; exit 3 on violation. |
| `ALTER TABLESPACE ... READ ONLY` / `READ WRITE` (export window) | Required for classic TTS | Required for classic TTS | Same flip-and-restore in `sql/tts_set_readonly.sql`. |
| `V$TRANSPORTABLE_PLATFORM` (endian inventory), `V$DATABASE.platform_name` | Present | Present | Same endian/convert decision (`sql/endian_platform_check.sql`). |
| RMAN `CONVERT` (different endian) of transported datafiles | Supported | Supported | T3 runbook (`#xtts`, `#endian-convert`); convert decision computed read-only first. |
| Cross-platform transport read-only downtime | Standard read-only window | **Reduced** read-only window for transportable workflows | Behaviourally transparent to the readiness driver; note the shorter window when planning the 23ai source cutover in `#xtts`. |
| Full Transportable Export/Import (FTEX) + Data Pump TRANSPORT_DATAFILES plug-in | Supported (12c+) | Supported | Same plug-in step in the runbook; encrypted-TS need wallet/keystore handling on both. |

## ZDM & heterogeneous migration

| Aspect | 19c | 23ai | Note |
|--------|-----|------|------|
| `zdmcli migrate database ... -eval` (non-destructive evaluation) | Supported source | Supported source | `scripts/zdm_precheck.sh` runs `-eval` only on both; cutover (no `-eval`) is T3. |
| ZDM physical (Data Guard) vs logical (Data Pump/GoldenGate) methods | Supported | Supported | Method is driven by the response file; transparent to the eval driver. |
| Oracle Database Gateway / Heterogeneous Services (HS) over DB link, `HS_*` dictionary, `DBA_DB_LINKS` | Supported | Supported | Same readiness probe (`sql/heterogeneous_gateway_check.sql`); ORA-28500/02019 trip the precheck on both. |
| GoldenGate non-Oracle staging / extract-replicat | Supported | Supported | Setup + cutover is T3 (`#heterogeneous`); supplemental-logging readiness reported by `sql/migration_source_readiness.sql`. |

## Non-prod data masking / subsetting

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `STANDARD_HASH(col,'SHA256')` (HASH / SHUFFLE_NA techniques) | Available (EE) | Available | Identical PL/SQL in `sql/mask_apply.sql`; no branch. |
| `SYS_CONTEXT('USERENV','DB_UNIQUE_NAME')` prod guard | Present | Present | Same layered refusal on both: UNCONDITIONAL `%PROD%`/`%PRD%` block (ENV_TAG cannot override) + required `DATABASE_PROPERTIES ODB_NONPROD_MARKER` + `CONFIRM_APPLY=APPLY` commit gate. |
| Dynamic UPDATE/DELETE via `EXECUTE IMMEDIATE` (NULLIFY/FIXED/EMAIL/SUBSET) | Supported | Supported | Same techniques; SUBSET deletes converge on re-run. |
| Native VECTOR/JSON columns as mask targets | Not present | Present | A 23ai-only datatype column can be a mask target on 23ai; rule must use a compatible technique (e.g. NULLIFY) — no 19c equivalent. |

## Migration source readiness snapshot

`sql/migration_source_readiness.sql` uses `WHENEVER SQLERROR CONTINUE` and only
objects present on both releases (`V$DATABASE`, `V$PARAMETER`, `NLS_DATABASE_PARAMETERS`,
`DBA_TABLESPACES`, `V$ENCRYPTION_WALLET`, `V$ARCHIVED_LOG`, `DBA_OBJECTS`, `DBA_REGISTRY`,
`DBA_TAB_COLS`). It degrades gracefully where a section is empty (e.g. no PDBs on 19c
non-CDB). No version branch required.

## Deprecations / desupport relevant to this domain (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All cloning/refresh/migration here is
  multitenant-first; non-CDB clone/refresh applies only on 19c.
- **Traditional `exp`/`imp`: long deprecated; use Data Pump.** This skill uses only
  `expdp`/`impdp`.
- **Data Pump is forward-compatible only** — set `VERSION=` at export for any load into an
  older release; otherwise assume same-or-newer target.
- No deprecated `V$` / `DBA_*` / `ALL_*` views or removed parameters from the 19c->23ai
  jump are used by this skill; all queries target objects present in both.

## General

- All `V$` / `DBA_*` / `ALL_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used
  here are present and behave identically on both releases.
- Encrypted tablespaces (TTS/XTTS) require wallet/keystore handling on both; no key
  material in any file.
- Any future per-version branch should be added to the relevant wrapper/SQL and noted
  here, per `_common/references/conventions.md` section 11.
