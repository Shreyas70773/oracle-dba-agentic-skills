# Multitenant (CDB / PDB) - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the multitenant skill — PDB status monitoring, PDB
open/close, save state, clone / snapshot copy, unplug/plug, CDB-level Resource Manager,
lockdown profiles, PDB relocation, and application containers. All SQL / DDL in this skill
is written to run on BOTH releases; where behaviour differs the wrapper either branches or
the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **non-CDB is DESUPPORTED in 23ai.** 19c is CDB-by-default but still allows non-CDB;
  23ai is **CDB-only**. This skill never assumes non-CDB; it operates on whatever
  container `dba_ai_conn` selects (or `CDB$ROOT` where the DDL requires it). The only
  practical effect: on 23ai every database is a CDB, so the skill always applies.
- **PDB DDL is version-neutral.** `ALTER PLUGGABLE DATABASE ... OPEN/CLOSE/SAVE STATE/
  DISCARD STATE/UNPLUG`, `CREATE PLUGGABLE DATABASE ... FROM/USING/RELOCATE/AS APPLICATION
  CONTAINER`, and `DROP PLUGGABLE DATABASE ...` are **identical** on 19c and 23ai. No
  branching in the open/close/save-state/clone/unplug family.
- **Lockdown profiles & `DBMS_RESOURCE_MANAGER` CDB API** are present and behave the same
  on both; 23ai adds *more* disable-able features and *finer* resource directives, but the
  portable forms this skill emits (DISABLE FEATURE rules; per-PDB SHARES) are unchanged.
- **Views are stable.** `V$PDBS`, `CDB_PDBS`, `DBA_PDBS`, `DBA_PDB_SAVED_STATES`,
  `PDB_PLUG_IN_VIOLATIONS`, `DBA_CDB_RSRC_PLANS`, `DBA_CDB_RSRC_PLAN_DIRECTIVES`,
  `DBA_LOCKDOWN_PROFILES`, `DBA_APPLICATIONS`, `DBA_APP_VERSIONS`, `DBA_APP_PDB_STATUS`
  exist with the same columns used here on both releases.
- **Default PDB limit**: EE has no small license-imposed PDB cap the way SE2 does; large
  consolidations behave the same on both. (23ai continues to raise practical maxima.)

## PDB status monitoring (`check_pdb_status.*`, `sql/pdb_status.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `V$PDBS` (NAME, OPEN_MODE, RESTRICTED, CON_ID) | Present | Present | Same query; no branch. |
| `CDB_PDBS` / `DBA_PDBS` (STATUS, application root/PDB flags) | Present | Present | Same join; `pdb_id` = `con_id`. |
| `DBA_PDB_SAVED_STATES` (STATE, INSTANCE_NAME, CON_ID) | Present | Present | Same saved-state lookup. |
| `PDB_PLUG_IN_VIOLATIONS` (NAME, CAUSE, TYPE, STATUS, MESSAGE, TIME) | Present | Present | Same violations report; unresolved => RESTRICTED. |
| `V$INSTANCE.VERSION_FULL`, `V$DATABASE.CDB` | Present | Present | Used for context line. |
| `FETCH FIRST n ROWS ONLY` row-limiting | Supported | Supported | Used freely; no rownum fallback. |
| Additional lockdown / application columns | Fewer | More (extra app/lockdown attributes) | Skill selects only columns present in BOTH; extra 23ai columns are simply not queried. |

## PDB open/close, save state (`pdb_open_close.*`, `save_pdb_state.*`, their SQL)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER PLUGGABLE DATABASE <p> OPEN [READ WRITE|READ ONLY|UPGRADE] [FORCE]` | Supported | Supported | Same builder; no branch. |
| `ALTER PLUGGABLE DATABASE <p> CLOSE [IMMEDIATE]` | Supported | Supported | Same. |
| `ALTER PLUGGABLE DATABASE ALL OPEN` / `... SAVE STATE` | Supported | Supported | `ALL` loop skips `PDB$SEED` and `con_id<=2`. |
| `SAVE STATE` / `DISCARD STATE` persistence across CDB restart | Supported | Supported | Identical; captures the CURRENT mode. |
| Auto-open behaviour on CDB startup w/o saved state | PDB stays MOUNTED | Same | Save-state wrapper documents this. |
| Data Guard: saved state honoured on standby after role change | True | True | Run save-state on the PRIMARY (noted in the SQL header + wrapper). |

## PDB clone / snapshot copy (`pdb_clone.*`, `sql/pdb_clone.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE PLUGGABLE DATABASE <t> FROM <s>` (local hot clone) | Supported (needs ARCHIVELOG + LOCAL UNDO) | Supported | Same DDL; precheck verifies ARCHIVELOG. |
| `... SNAPSHOT COPY` (copy-on-write) | Supported on CoW storage (ACFS/ASM/supported NFS) | Supported | Selected via `--kind snapshot`; storage prerequisite is operational, not a syntax branch. |
| `FILE_NAME_CONVERT=(...)`, `STORAGE (MAXSIZE ...)` | Supported | Supported | Same; passed through from `--file-convert` / `--storage-max`. |
| Refreshable clone (`REFRESH MODE [AUTO]`) / split-mirror | Supported | Supported; 23ai improves refreshable-clone + relocation cut-over | Refreshable / split-mirror variants are deliberately left to the relocation/refresh runbook, not the basic clone wrapper. |
| New PDB created MOUNTED | True | True | Wrapper opens it RW afterwards (separate logged step). |

## PDB unplug / plug (`pdb_unplug.*`, `sql/pdb_unplug.sql`, runbook `#pdb-plug`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER PLUGGABLE DATABASE <p> UNPLUG INTO '<file>.xml'` | Supported | Supported | T2 wrapper; PDB left UNPLUGGED (not dropped). |
| `UNPLUG INTO '<file>.pdb'` (single archive incl. datafiles) | Supported | Supported | `--archive pdb`. |
| `DBMS_PDB.CHECK_PLUG_COMPATIBILITY` | Supported | Supported | Used in the `#pdb-plug` runbook pre-flight. |
| `CREATE PLUGGABLE DATABASE <p> USING '<manifest>' [COPY|NOCOPY|MOVE] [AS CLONE]` | Supported | Supported | T3 runbook only; same syntax. |
| `DROP PLUGGABLE DATABASE <p> KEEP|INCLUDING DATAFILES` | Supported | Supported | T3 (`#pdb-drop`); refused by the T2 wrappers. |
| Endianness: PLUG/RELOCATE do NOT convert endianness | True | True | Cross-endian moves are XTTS (cloning/migration skill), explicitly out of scope here. |

## CDB-level Resource Manager (`cdb_resource_manager.*` + SQL)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_RESOURCE_MANAGER.CREATE_CDB_PLAN / CREATE_CDB_PLAN_DIRECTIVE / UPDATE_CDB_PLAN_DIRECTIVE` | Supported | Supported | Same pending-area workflow; idempotent upsert of directives. |
| Per-PDB `SHARES` (relative CPU/parallel weighting) | Supported | Supported | Portable form emitted by the wrapper. |
| `UTILIZATION_LIMIT`, `PARALLEL_SERVER_LIMIT` directives | Supported | Supported | Reported in postcheck echo; not set by default (kept minimal/portable). |
| Memory directives (`MEMORY_MIN`, finer caps) | Limited | 23ai adds finer per-PDB memory directives | Skill sets only portable SHARES defaults; finer 23ai directives are an opt-in operator extension, noted here. |
| `ALTER SYSTEM SET RESOURCE_MANAGER_PLAN='<plan>'|'' SCOPE=BOTH` | Supported | Supported | Same activate/deactivate. Internal `FORCE:`/scheduler-window prefixes tolerated in postcheck. |
| `DBA_CDB_RSRC_PLANS`, `DBA_CDB_RSRC_PLAN_DIRECTIVES` | Present | Present | Same idempotency probe + postcheck. |
| Must run from `CDB$ROOT` | True | True | Wrapper precheck enforces `CON_NAME=CDB$ROOT`. |

## Lockdown profiles (`lockdown_profile.*`, `sql/lockdown_profile.sql`, `sql/lockdown_assign.sql`)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE/DROP LOCKDOWN PROFILE` (CDB$ROOT) | Supported | Supported | apply creates if absent; DROP is T3 (`#lockdown-drop`). |
| `ALTER LOCKDOWN PROFILE <p> DISABLE/ENABLE FEATURE|OPTION|STATEMENT = (...)` | Supported | Supported | Skill uses the portable DISABLE FEATURE form; CLEAR for drop-rule. |
| `CLEAR FEATURE = (...)` to remove a rule | Supported | Supported | drop-rule path. |
| Disable-able feature catalogue | Base set | 23ai adds new features/options that can be disabled | Skill validates rule names as identifiers and passes them through; new 23ai features work without code change. Document any site-specific rule set in change control. |
| `DBA_LOCKDOWN_PROFILES` (RULE_TYPE, RULE, STATUS) | Present | Present | Same reconcile/postcheck query. |
| `ALTER SYSTEM SET PDB_LOCKDOWN='<p>' SCOPE=BOTH` inside the PDB | Supported | Supported | assign path via `ALTER SESSION SET CONTAINER`. |

## PDB relocation (runbook `#pdb-relocate`)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `CREATE PLUGGABLE DATABASE <p> FROM <p>@<dblink> RELOCATE [AVAILABILITY MAX]` | Supported | Supported | Same syntax; run from TARGET CDB$ROOT over a wallet-backed DB link. |
| Online relocation w/ connection hand-off (`AVAILABILITY MAX`) | Supported | Supported; 23ai improves session draining at cut-over | Behaviourally smoother on 23ai; command unchanged. |
| Source PDB auto-dropped at cut-over `OPEN` | True | True | Rollback discipline in the runbook reflects this. |
| TDE key export/import across relocate | `ADMINISTER KEY MANAGEMENT EXPORT/IMPORT KEYS` | Same | Required when source PDB is encrypted; steps in the runbook. |
| LOCAL UNDO + ARCHIVELOG prerequisite | Required | Required | Pre-flight verifies on both CDBs. |

## Application containers (runbook `#app-container`)

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `CREATE PLUGGABLE DATABASE <r> AS APPLICATION CONTAINER` | Supported | Supported | Same DDL. |
| `ALTER PLUGGABLE DATABASE APPLICATION <a> BEGIN/END INSTALL|UPGRADE|PATCH` | Supported | Supported | Versioned application lifecycle; same forms. |
| `ALTER PLUGGABLE DATABASE APPLICATION <a> SYNC` (per-PDB / ALL) | Supported | Supported; 23ai improves sync robustness | Sync each app PDB in its own window. |
| `SHARING = DATA|METADATA|EXTENDED DATA|NONE` on shared objects | Supported | Supported | Same object-sharing model. |
| `DBA_APPLICATIONS`, `DBA_APP_VERSIONS`, `DBA_APP_PDB_STATUS`, `DBA_APP_STATEMENTS` | Present | Present | Same inventory/verification queries. |
| Application root provisioning / privileges | Supported | 23ai adds finer privilege/lifecycle controls | Portable forms in the runbook; note site privilege model in change control. |

## Deprecations / desupport relevant to multitenant (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All work here is multitenant; on 23ai
  every database is a CDB, so the skill always applies. No non-CDB-only paths exist.
- **`exp`/`imp` (legacy) for PDB content**: long deprecated; this skill never uses them.
- No deprecated `V$`/`DBA_*`/`ALL_*` views or removed parameters from the 19c->23ai jump
  are used; all queries target objects present in both.

## General

- All `V$`/`DBA_*`/`ALL_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here
  exist and behave identically on both releases.
- SNAPSHOT COPY, refreshable clones, online relocation, and TDE export/import depend on
  the relevant storage / option being present on BOTH releases — these are operational
  prerequisites, not syntax branches.
- Any future per-version branch should be added to the relevant wrapper/SQL and noted
  here, per `_common/references/conventions.md` section 11.
