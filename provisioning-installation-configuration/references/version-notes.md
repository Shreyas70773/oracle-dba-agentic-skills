# Provisioning, Installation & Configuration - version notes (19c vs 23ai)

Scope: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)** Enterprise
Edition that matter to provisioning/installation/configuration — RDBMS & Grid binary
installs, ASM disk groups, DBCA / custom CDB creation, PDB creation, listener /
tnsnames / sqlnet, init/spfile parameters & fleet baselines, NLS/character set, database
links, directory objects, default tablespaces, and block-size/storage standards. All
SQL / scripts in this skill run on BOTH releases; where behaviour differs the wrapper
branches or the operator follows the per-version note here (per
`_common/references/conventions.md` section 11).

## At-a-glance summary

- **non-CDB is desupported in 23ai.** Every database this skill creates is a
  **multitenant CDB** (`ENABLE PLUGGABLE DATABASE` / `-createAsContainerDatabase true`).
  19c is CDB-by-default; 23ai is CDB-only. No script ever assumes non-CDB.
- **Most DDL/commands are version-neutral.** `CREATE PLUGGABLE DATABASE`,
  `CREATE OR REPLACE DIRECTORY`, `CREATE [PUBLIC] DATABASE LINK`,
  `ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE`, `ALTER SYSTEM SET ... SCOPE/COMMENT`,
  `CREATE DISKGROUP`, listener/tns/sqlnet file formats — all run unchanged on both.
- **PDB count without the Multitenant option differs.** 19c EE allows **3** user PDBs
  without the licensed Multitenant option; 23ai raises the free limit substantially.
  The `CREATE PLUGGABLE DATABASE` statement is identical — only the licensed limit differs.
- **Character set: AL32UTF8 is the modern default** on both; conversion of an existing
  DB's character set is an L3, runbook-only procedure on both releases (DMU / scan).
- **Secrets are wallet-only on both.** SQLcl saved connection `dba_ai_conn`;
  RMAN/expdp/dbca SYS/SYSTEM via wallet aliases; never plaintext.

## RDBMS / Grid Infrastructure installation

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Image-based (gold image) install: unzip home, `runInstaller -applyRU`, `root.sh` | Supported (19c introduced image-based homes) | Supported; same flow | Runbook `#rdbms-install` / `#grid-install` — same ordered steps, version-specific RU/OPatch noted inline |
| Silent response file (`-silent -responseFile`) | Supported | Supported | Same; response-file keys mostly identical (verify `INSTALL_TYPE`, `oracle.install.*`) |
| OS / kernel prerequisites | `oracle-database-preinstall-19c` RPM | `oracle-database-preinstall-23ai` (or `23c`) RPM; newer kernel/glibc floors | Runbook calls the correct preinstall package per release |
| `cluvfy` / orachk pre-checks | Supported | Supported (AHF/orachk bundled) | Runbook runs the release-appropriate checks |
| Read-only Oracle home (`roohctl -enable`) | Optional | Default-friendly | Note in runbook; affects where the spfile/dbs land |

## ASM disk groups

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE DISKGROUP ... REDUNDANCY ... ATTRIBUTE 'compatible.asm'/'compatible.rdbms'` | Supported | Supported | Same `asm_diskgroup_create.sql`; `--compat-asm`/`--compat-rdbms` templated (use 19.0.0.0 vs 23.0.0.0 per release) |
| Redundancy types EXTERNAL/NORMAL/HIGH | Supported | Supported | Wrapper validates the set |
| FLEX / EXTENDED redundancy disk groups | Supported (12.2+) | Supported; refined defaults | Wrapper accepts FLEX/EXTENDED; site sets failure-group layout in the runbook |
| `V$ASM_DISKGROUP` / `V$ASM_DISK` / `V$ASM_OPERATION` columns | Present | Present | Same `asm_status.sql`; no branch |
| AU size 1..64 MB | Supported | Supported | Wrapper validates |

## DBCA / CDB creation

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `dbca -silent -createDatabase -createAsContainerDatabase true` | Supported | Supported | Same `create_cdb_dbca.{sh,ps1}`; CDB always |
| `-numberOfPDBs` / `-pdbName` | Supported | Supported | Same |
| Seed-based templates (`General_Purpose.dbc`) | Supported | Supported (template names may differ slightly) | `--template` is overridable; default validated by the operator per home |
| `CREATE DATABASE ... ENABLE PLUGGABLE DATABASE ... LOCAL UNDO ON` | Supported | Supported (mandatory CDB) | Same `create_database_custom.sql` template |
| EM Express config | `-emConfiguration DBEXPRESS`/`NONE` | Same; EM Express present | This skill uses `NONE` (monitoring is the monitoring skill's job) |
| Password file / SYS,SYSTEM provisioning | wallet aliases on STDIN | same | dbca reads SYS/SYSTEM from the wallet on STDIN, never argv |

## PDB creation (multitenant)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE PLUGGABLE DATABASE ... FROM PDB$SEED ... FILE_NAME_CONVERT` | Supported | Supported | Same `pdb_create.sql`; identical DDL |
| `ALTER PLUGGABLE DATABASE ... OPEN READ WRITE` + `SAVE STATE` | Supported | Supported | Same; auto-open persisted on both |
| `V$PDBS`, `DBA_PDB_SAVED_STATES`, `CDB_DATA_FILES` | Present | Present | Same `pdb_status.sql` |
| Free user-PDB limit without Multitenant option | 3 | substantially higher | Operational note only; DDL unchanged |
| Admin password handling | wallet alias or LOCKED throwaway | same | `pdb_create.sql` locks admin if no wallet alias; never plaintext |

## Listener / tnsnames / sqlnet

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `listener.ora` / `tnsnames.ora` / `sqlnet.ora` file syntax | Same | Same | Same idempotent file editors; timestamped backups before edits |
| `lsnrctl status/start/reload` | Same | Same | Same |
| `tnsping` | Same | Same | Same connectivity check |
| TCPS / wallet-based TLS | Supported | Supported; stronger cipher defaults | Network-encryption/TLS *setup* is the security skill's L3 runbook; here we only place the listener/alias |
| Dynamic vs static service registration | Same | Same | Static registration is documented in the runbook |

## init/spfile parameters & fleet baseline

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER SYSTEM SET ... SCOPE=BOTH|SPFILE|MEMORY COMMENT='...'` | Supported | Supported | Same `spfile_parameter_set.sql`; parameter-name agnostic |
| `V$PARAMETER` / `V$SPPARAMETER` (`display_value`, `isspecified`) | Present | Present | Same `spfile_parameter_show.sql` / baseline check; no branch |
| Static-parameter set (restart required) | Same semantics | Same | Wrapper warns + forces SCOPE=SPFILE; NEVER bounces the instance (bounce = T3 runbook) |
| Deprecated/removed parameters | (e.g. some 11g/12c relics already gone) | More parameters deprecated/removed vs 19c | Baseline `check` reports **MISSING** for a name absent on the target release so you prune the manifest |
| Result cache / In-Memory / optimizer defaults | 19c defaults | several new 23ai defaults | A 19c baseline applied to 23ai may show MISSING/DRIFT on a few names — review per release, do not blindly force |

## Character set / NLS

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Recommended DB character set | AL32UTF8 | AL32UTF8 | New DBs created AL32UTF8 by default in this skill |
| National character set | AL16UTF16 | AL16UTF16 | Default in `create_database_custom.sql` |
| Changing an existing DB's character set | DMU + `ALTER DATABASE CHARACTER SET` (constrained) | Same approach | L3, runbook-only on both (`#charset-nls`) — scan first; superset-only direct change |
| `NLS_*` instance/session parameters | Supported | Supported | Set via `spfile_parameter` (instance) or session; documented in `#charset-nls` |
| Default time zone file version | 19c TZ files | newer TZ files in 23ai | TZ patching is the patching skill's job; noted in the runbook for new-DB creation |

## Database links / directory objects / default tablespaces

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE [PUBLIC] DATABASE LINK ... CONNECT TO [CURRENT_USER] USING '<tns>'` | Supported | Supported | Same `dblink_create.sql`; wallet-resolved fixed-user creds (no inline IDENTIFIED BY) |
| `DBA_DB_LINKS` / `ALL_DB_LINKS` | Present | Present | Same |
| Schema-level privilege model for links | classic | 23ai adds schema-privilege niceties | DDL above unchanged; advanced grants are the security skill's domain |
| `CREATE OR REPLACE DIRECTORY` + `GRANT READ,WRITE ON DIRECTORY` | Supported | Supported | Same `directory_object_create.sql`; `DBA_DIRECTORIES` present in both |
| `ALTER DATABASE DEFAULT [TEMPORARY] TABLESPACE` + `DATABASE_PROPERTIES` | Supported | Supported | Same `default_tablespace_set.sql`; multitenant sets the connected container |

## Block size / storage standard

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DB_BLOCK_SIZE` (DB default, set at CREATE DATABASE) | 2K-32K; 8K default | Same; 8K default | L3 design decision — set once at creation; cannot change a tablespace's block size after the fact (only multiple block sizes via `DB_nK_CACHE_SIZE` + non-default-blocksize tablespaces). Runbook `#blocksize-storage` |
| Multiple block sizes (`DB_nK_CACHE_SIZE`) | Supported | Supported | Documented in the runbook; rarely needed (transport edge cases) |
| Bigfile vs smallfile default | smallfile default | smallfile default | Storage standard documented in `#blocksize-storage` |
| ASM AU size vs DB block size interplay | Same guidance | Same | Covered in the storage-standard runbook |

## Deprecations / desupport relevant to provisioning (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All creation paths produce a CDB.
- **Traditional `exp`/`imp`: long deprecated** — not used by this skill.
- **A few init parameters are deprecated/removed** in 23ai vs 19c; the baseline drift
  report flags them as MISSING so the manifest can be pruned per release.
- No deprecated `V$`/`DBA_*`/`ALL_*` views used here are removed in the 19c->23ai jump;
  all queries target objects present in both.

## General

- All `V$` / `DBA_*` / `ALL_*` objects and SQL constructs used here are present and
  behave identically on both releases.
- Anything that genuinely differs is branched in the wrapper (e.g. `--compat-asm`
  19.0.0.0 vs 23.0.0.0) or called out in the relevant runbook section. Add any new
  per-version branch to the wrapper and note it here, per conventions section 11.
