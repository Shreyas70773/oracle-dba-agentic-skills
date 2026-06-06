# Exadata / Engineered Systems - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the Exadata skill — exachk/AHF health, storage-cell
management (cellcli/dcli), Exadata patching (patchmgr/opatchauto/datapatch), IORM/DBRM,
Smart Scan / flash cache tuning, and expansion/scale-out (ASM). All SQL / cellcli / host
commands in this skill are written to run on BOTH releases; where behaviour differs the
wrapper branches or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Cell / fabric / patchmgr commands are driven by the Exadata IMAGE version, not the
  RDBMS version.** `cellcli`, `dcli`, `patchmgr`, switch firmware, flash cache and IORMPLAN
  syntax are the **same** whether the database homes are 19c or 23ai. The image (X7…X11M,
  e.g. 19.x/22.x/23.x Exadata System Software) decides cell behaviour, not the DB release.
- **The only RDBMS-version-sensitive patch step is `datapatch`** (loads the RU's SQL into
  the data dictionary). The `datapatch -verbose` command is identical; the SQL it applies
  differs per release — verify with `dba_registry_sqlpatch` (present on both).
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; in-DB work targets
  whatever container `dba_ai_conn` selects. CDB-level resource plans drive PDB IORM shares.
- **All `V$`/`GV$`/`DBA_*` views this skill queries exist on both releases** —
  `V$CELL`, `V$CELL_STATE`, `V$ASM_DISKGROUP`, `V$ASM_DISK`, `V$ASM_OPERATION`,
  `V$ASM_ATTRIBUTE`, `V$RSRC_PLAN`, `V$RSRC_CONSUMER_GROUP`, `DBA_RSRC_PLAN_DIRECTIVES`,
  `DBA_CDB_RSRC_PLAN_DIRECTIVES`, `V$SYSSTAT` offload stats, `V$SQL` offload columns,
  `DBA_TABLES.CELL_FLASH_CACHE`. `FETCH FIRST n ROWS ONLY` is used and supported on both.

## exachk / AHF (Autonomous Health Framework)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `exachk` standalone vs AHF `ahfctl`/`tfactl` | Both; AHF preferred (TFA+exachk+compliance) | AHF is the standard; `ahfctl analysis --type exachk` | `scripts/run_exachk.*` prefers `ahfctl`, falls back to `exachk`. Read-only either way. |
| Report formats (HTML/zip) | Same | Same | Newest `*.zip`/`*.html` surfaced; a failing best practice is a FINDING, not a failure. |
| Runs against whichever DB homes exist | Yes | Yes | exachk is image/host-driven; not RDBMS-version-branching. |

## Storage cell management (cellcli / dcli)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `LIST CELL/CELLDISK/GRIDDISK/PHYSICALDISK/FLASHCACHE/FLASHLOG/IORMPLAN/ALERTHISTORY` | Image-driven | Same | `scripts/cell_status.*` uses LIST-only verbs; no RDBMS branch. |
| `CREATE/ALTER/DROP GRIDDISK/CELLDISK/FLASHCACHE`, `ALTER PHYSICALDISK`, predictive-disk auto-management | Image-driven | Same | All in `#cell-management` (T3). Auto-disk-management default ON on both. |
| ASM `OFFLINE/ONLINE/DROP/ADD DISKS IN FAILGROUP`, `asmdeactivationoutcome` safety | Supported | Supported | Same SYSASM commands; redundancy-safety check identical. |
| `V$ASM_DISK.mode_status/state`, `V$ASM_OPERATION` resync/rebalance | Present | Present | Same monitoring queries; no branch. |

## Exadata patching (patchmgr / opatchauto / datapatch)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `patchmgr -cells ... -patch [-rolling]`, `-ibswitches ... -upgrade`, `-dbnodes ... -upgrade` | Image-driven | Same commands | `scripts/patch_precheck.*` runs ONLY `-precheck`/`-patch_check_prereq` (T2); APPLY is `#exadata-patching` (T3). Use the patchmgr shipped *with* the patch. |
| RoCE vs InfiniBand switch flag | `-ibswitches` (IB); RoCE on newer images may use `-roce_switches` | RoCE on modern racks | Runbook notes both; operator picks per fabric/image. |
| `opatchauto apply -oh <HOME>` for GI/RDBMS (rolling on RAC) | Supported | Supported | Same; runbook step D. |
| `datapatch -verbose` (loads RU SQL) | Same command | Same command | The one RDBMS-version-sensitive step (different SQL applied). Verify `dba_registry_sqlpatch`. |
| `dba_registry_sqlpatch` (patch registry view) | Present | Present | Same verification query. |
| Standby-first / DG-aware patch order | Best practice | Best practice | Runbook mandates standby-first; defer role transitions to the Data Guard skill. |
| `asmdeactivationoutcome=Yes` gate before rolling cell patch | Required | Required | Precheck + runbook both verify redundancy supports offlining a cell. |

## IORM / DBRM

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `cellcli ALTER IORMPLAN objective/dbplan/catplan` | Image-driven | Same | Cell IORM config is T3 `#iorm-config`; `scripts/iorm_status.*` reads it (LIST). |
| `LIST METRICCURRENT WHERE objectType='IORM_DATABASE'/'IORM_CATEGORY'` | Present | Present | Same metric reads. |
| `ALTER SYSTEM SET RESOURCE_MANAGER_PLAN` (activate existing plan) | Supported | Supported | T2 `scripts/dbrm_plan_apply.*` + `sql/dbrm_plan_apply.sql`; identical, no branch. |
| `DBMS_RESOURCE_MANAGER` plan-definition API (CREATE_PLAN/CONSUMER_GROUP/PLAN_DIRECTIVE, pending area) | Supported | Supported | Plan-definition DDL is T3 `#iorm-config`; API identical on both. |
| CDB resource plan for PDB shares (`CREATE_CDB_PLAN*`) drives multitenant IORM | Supported (multitenant) | Supported (CDB-only) | 23ai is CDB-only; use CDB plan for PDB shares. `DBA_CDB_RSRC_PLAN_DIRECTIVES` present on both. `sql/iorm_status.sql` reads PDB shares via `V$PDBS` + that view. |
| `V$RSRC_PLAN`, `V$RSRC_CONSUMER_GROUP`, `DBA_RSRC_PLAN_DIRECTIVES` | Present | Present | Same; `is_top_plan`/`con_id` filter works on both. |

## Smart Scan / flash cache

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Offload stats in `V$SYSSTAT` ("cell physical IO ... eligible for predicate offload", "... returned by smart scan", "... saved by storage index", "cell flash cache read hits") | Present | Present | `sql/smartscan_diagnostics.sql` / `exadata_health_summary.sql` use these; no branch. |
| `V$SQL.io_cell_offload_eligible_bytes`, `io_interconnect_bytes` | Present | Present | Top-offloaded-SQL query identical. |
| `DBA_TABLES/DBA_INDEXES.CELL_FLASH_CACHE` attribute (KEEP/DEFAULT/NONE) + `ALTER ... STORAGE(CELL_FLASH_CACHE ...)` | Supported | Supported | T2 `scripts/flashcache_hint.*` + `sql/flashcache_hint_apply.sql`; reversible, identical. |
| `cellcli ALTER/CREATE/DROP FLASHCACHE`, `flashCacheMode` (WriteBack/WriteThrough), `FLUSH` | Image-driven | Same | Cell flash cache sizing/mode is T3 `#flashcache-tuning`; FLUSH-before-drop mandatory on both. |
| Storage Index / columnar flash cache | Present; improves with newer images | Present; further improvements | Behaviourally transparent to this skill's read-only diagnostics; management commands unchanged. |
| Smart Scan prerequisites (`cell_offload_processing=TRUE`, direct-path/serial-direct-read, full-scan access) | Same | Same | `smartscan_diagnostics.sql` checks the same anti-pattern parameters. |

## Expansion / scale-out (ASM)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER DISKGROUP ... ADD/DROP DISK ... REBALANCE POWER n` | Supported | Supported | T3 `#expansion`; `sql/expansion_readiness.sql` is the read-only pre-flight. |
| `V$ASM_DISKGROUP`, `V$ASM_DISK`, `V$ASM_OPERATION`, `V$ASM_ATTRIBUTE`, `asm_power_limit` | Present | Present | Same readiness queries; no branch. |
| `compatible.asm` / `compatible.rdbms` / `cell.smart_scan_capable` attributes gate new-gen cells | One-way raise | One-way raise (may require higher floors for newer hardware) | Runbook raises them FIRST only if pre-flight shows it is required; raising is irreversible (documented as a rollback caveat). |
| `addnode.sh` / `deletenode` for compute-node expansion (GI/RAC) | Supported | Supported | Cluster/RAC mechanics deferred to the RAC/HA skill; runbook gives the entry step. |

## Deprecations / desupport relevant to Exadata (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All in-DB work targets the container
  `dba_ai_conn` selects; multitenant IORM uses CDB resource plans on both.
- **Exadata image floor for new hardware**: newer cell/compute generations require a
  minimum image + `compatible.*` floor. Patch new nodes to the existing rack's image
  BEFORE joining (runbook `#expansion` pre-flight); a 19c-era rack cannot join a newer-gen
  cell at an older image.
- No deprecated `V$`/`DBA_*` views or removed parameters from the 19c->23ai jump are used
  by this skill; every query targets objects present in both releases.

## General

- The `.sh` and `.ps1` for each task are behaviour-equivalent; host tooling differences
  (Linux `dcli`/`cellcli` vs a Windows management host with the cell tools in PATH) are
  handled by runner auto-detection — off-cluster, the read-only scripts log `noop` and
  fall back to the in-DB summary.
- Compression beyond the Exadata-included features and any option-licensed capability
  follow the same licensing rules on BOTH releases; this skill keeps license-safe,
  read-first defaults and pushes destructive cell/IORM/flash/expansion work to runbooks.
- Any future per-version OR per-image branch should be added to the relevant wrapper and
  noted here, per `_common/references/conventions.md` section 11.
