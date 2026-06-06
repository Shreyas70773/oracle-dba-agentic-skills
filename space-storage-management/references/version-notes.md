# Space & Storage Management — version notes (Oracle 19c vs 23ai)

Records behavioural deltas between Oracle Database 19c EE and 23ai EE that matter
for this domain. All scripts/SQL in this skill must run on **both** editions; where
a construct differs, branch on version or document the per-version command in
`runbooks.md`. (See `_common/references/conventions.md` section 11.)

> Topology assumption: Enterprise Edition, single_instance and Data Guard, on-prem.
> ASM via Grid Infrastructure. Many "online" reorg features below are EE-only.

---

## 1. Online segment MOVE — `ALTER TABLE ... MOVE ONLINE` (segment_reorg)

`segment_reorg.sh` / `segment_reorg.ps1` use `ALTER TABLE ... MOVE ONLINE ...
UPDATE INDEXES`. This is EE online table redefinition. Caveats that the reorg
wrappers explicitly defer to this file:

| Object type | 19c | 23ai | Note |
|-------------|-----|------|------|
| Heap table (non-partitioned) | MOVE ONLINE supported | MOVE ONLINE supported | Indexes kept usable with `UPDATE INDEXES`. |
| Partitioned table | `ALTER TABLE ... MOVE PARTITION p ONLINE` per partition (19c) | same; whole-table online move still partition-aware | The reorg wrapper moves the **table** segment; for partitioned tables move **partition by partition** (loop), or use `DBMS_REDEFINITION`. Do NOT assume a single whole-table MOVE relocates every partition. |
| Index-organized table (IOT) | MOVE ONLINE of the overflow/mapping has restrictions | relaxed but still verify | Prefer `DBMS_REDEFINITION` for IOTs with overflow segments. |
| Table with LOB columns | LOB segments are **not** automatically moved by a plain `MOVE` unless you name the LOB storage; SecureFile LOBs move online, BasicFile LOBs may force offline | SecureFile is the default; BasicFile LOB is **deprecated** | For BasicFile LOBs on 19c, the MOVE may not be fully online — schedule a window or migrate the LOB to SecureFile first. The reorg wrapper's free-space precheck does **not** size the LOB segment separately; account for LOB size manually. |
| Bitmap-join index / domain index present | MOVE ... UPDATE INDEXES may leave bitmap-join or domain (e.g. Text/Spatial) indexes **UNUSABLE** | same risk | The wrapper's defensive `REBUILD ONLINE` loop rebuilds B-tree/bitmap indexes; **domain indexes** (`ALTER INDEX ... REBUILD`) may need a domain-specific rebuild or `CTX_DDL` step — handle out-of-band and re-verify status. |

Bottom line for the wrapper: heap tables with SecureFile LOBs and ordinary B-tree
indexes are fully supported online on both editions. Partitioned/IOT/BasicFile-LOB/
domain-index cases need a human plan — treat as a candidate for the
`runbooks.md#datafile-segment-shrink` (segment) path or `DBMS_REDEFINITION`.

---

## 2. Segment / datafile shrink (runbooks.md#datafile-segment-shrink)

| Operation | 19c | 23ai | Note |
|-----------|-----|------|------|
| `ALTER TABLE ... SHRINK SPACE` | requires `ENABLE ROW MOVEMENT`; not valid for tables with rowid-dependent objects, certain function-based index situations, or SecureFile LOBs in some cases | same constraints; broader online support | Online but can hold brief locks at the `SHRINK SPACE` (vs `SHRINK SPACE COMPACT`) phase. T3 — runbook only. |
| `ALTER DATABASE DATAFILE ... RESIZE` (shrink below allocation) | fails with ORA-03297 if blocks above the new size are in use (above HWM) | same | Must lower the HWM first (shrink segments / move them out). T3. |
| Segment Advisor (`DBMS_SPACE.ASA_RECOMMENDATIONS`, `DBA_ADVISOR_*`) | available | available | Read-only diagnostic; safe to run as T1 before any shrink. |

---

## 3. Heat Map & ADO / ILM (runbooks.md#storage-tiering-ilm)

| Feature | 19c | 23ai | Note |
|---------|-----|------|------|
| Heat Map (`HEAT_MAP=ON`, `DBA_HEAT_MAP_SEG_HISTOGRAM`, `V$HEAT_MAP_SEGMENT`) | available | available | **Licensing:** Automatic Data Optimization (ADO) + Heat Map require the **Advanced Compression** option on both 19c and 23ai. Do not enable on a database not licensed for it. |
| ADO policies (`ALTER TABLE ... ILM ADD POLICY ...`) — ROW STORE COMPRESS / tiering | available | available; policy types extended | Compression and storage-tiering ADO policies both present. Verify with `DBA_ILMPOLICIES` / `DBA_ILMDATAMOVEMENTPOLICIES`. |
| `DBMS_ILM` / `DBMS_ILM_ADMIN` (manual ADO execution, customize parameters) | available | available | Use `DBMS_ILM.EXECUTE_ILM` to force evaluation; `DBMS_ILM_ADMIN.CUSTOMIZE_ILM` to tune thresholds. |
| Automatic In-Memory / Auto ADO tiering enhancements | n/a or limited | enhanced in 23ai | If a runbook step uses a 23ai-only policy clause, it is annotated inline; the 19c equivalent (or "skip") is given alongside. |

The ILM/tiering task is **automation -> No** (design + apply is human-judgement /
licensing-sensitive); it lives only as a Tier-3 runbook.

---

## 4. Temp tablespace management (temp_manage)

| Operation | 19c | 23ai | Note |
|-----------|-----|------|------|
| `ALTER TABLESPACE temp SHRINK SPACE KEEP <n>` | 11gR2+; supported | supported | Releases only **unused** temp extents; fully reversible (temp re-extends on demand). |
| `ALTER TABLESPACE ... ADD TEMPFILE` / `ALTER DATABASE TEMPFILE ... AUTOEXTEND` | supported | supported | Identical syntax. |
| `ALTER DATABASE DEFAULT TEMPORARY TABLESPACE` | supported | supported | Identical. |
| Temporary Undo (`TEMP_UNDO_ENABLED`) | available | available, default behaviour unchanged for permanent tables | Not driven by this skill; noted for completeness. |

Dropping a tempfile/temp tablespace is structural -> `runbooks.md#drop-tempfile` (T3).

---

## 5. Undo retention / sizing (undo_retention)

| Operation | 19c | 23ai | Note |
|-----------|-----|------|------|
| `ALTER SYSTEM SET undo_retention=<n> SCOPE=BOTH` | supported | supported | Persists to SPFILE with `SCOPE=BOTH/SPFILE`; instance-wide. |
| `ALTER TABLESPACE undo RETENTION GUARANTEE / NOGUARANTEE` | supported | supported | Identical; GUARANTEE can cause DML failures if undo TS too small. |
| `V$UNDOSTAT` / `tuned_undoretention` | available | available | Auto-tuned retention; `undo_retention` is a floor for GUARANTEE / a target otherwise. |

Creating a **new** undo tablespace and switching `undo_tablespace=...` then dropping
the old one is structural/destructive -> `runbooks.md#undo-tablespace-switch` (T3).
The `undo_retention` wrappers only tune retention + grow existing undo files (T2).

---

## 6. Archive log / FRA / diag space reclamation

| Operation | 19c | 23ai | Note |
|-----------|-----|------|------|
| RMAN `CROSSCHECK ARCHIVELOG ALL` / `DELETE ... ARCHIVELOG` | supported | supported | Identical. Deletion **within** retention / applied-to-standby / backed-up only (T2); beyond retention is T3. |
| RMAN `DELETE OBSOLETE` / `DELETE ... NOPROMPT` | supported | supported | Honours the configured retention policy; never deletes recovery-required files. |
| `ADRCI purge -age <minutes> -type {TRACE|INCIDENT|CDUMP|...}` | supported | supported | ADR home layout unchanged; `diagnostic_dest` resolves the ADR base. |
| `lsnrctl set log_status off` / listener `log.xml` under ADR | supported | supported | Listener log rotation via ADRCI (`adrci> purge`) or copy+truncate; same on both. |
| Unified audit trail vs `audit_file_dest` (.aud files) | both present; OS `.aud` files still written for SYS/mandatory audit | unified audit emphasized; OS `.aud` still present | `diag_cleanup` prunes the **OS** audit files under `audit_file_dest`; it does **not** purge `UNIFIED_AUDIT_TRAIL` (that is `DBMS_AUDIT_MGMT`, out of scope here). |

---

## 7. ASM SYSASM / OS-auth exception (asm_disk_manage)

`asm_disk_manage.sh` / `.ps1` are **host** operations against the ASM instance and
**cannot** use the sanctioned `connect_db` / `Connect-Db` helper:

- The shared `connect_db` helper opens the SQLcl saved connection `dba_ai_conn`,
  which targets a **database** instance, not the ASM instance.
- ASM administration runs on the host via `sqlplus "/ as sysasm"` (OS
  authentication) or `asmcmd`. The SQLcl MCP server is host-restricted (level 4 = no
  host commands), so it cannot front this task.
- Therefore the ASM wrapper shells to `sqlplus AS SYSASM` with **OS authentication
  only** — no credentials on argv/env, output passed through `_odb_redact`. This is a
  documented, intentional exception to the "always use connect_db" rule, not a
  contract violation. A future guarded `oracle-dba-ops` host MCP would front it.

This deltas-and-exceptions note is also cross-referenced from `SKILL.md`.

> 23ai note: ASM diskgroup attribute defaults and flex/normal/high redundancy syntax
> are unchanged for the add/rebalance/drop operations used here.
