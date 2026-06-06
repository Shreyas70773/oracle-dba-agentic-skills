# Oracle DBA - Routine Maintenance: TIER-3 Structural Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / DATA-MOVING / STRUCTURAL).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these structural changes. By design.
>   The T2 wrappers (`partition_maintenance`, `index_maintenance`) deliberately **refuse**
>   the operations below (non-ADD partition ops, partitioned-index/DROP) and point here.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not alter, do not drop.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). These structural DDLs generally do
  **not** need SYSDBA — they run as the segment owner or a DBA-privileged schema that
  `dba_ai_conn` maps to. **Never SYS/SYSTEM** unless a step explicitly says `AS SYSDBA`
  (none here normally do); if site policy forces SYSDBA for a `DBMS_REDEFINITION` grant,
  the operator supplies that privileged connection **interactively** — never the default.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv, env,
  files, or these runbooks. Placeholders like `<OWNER>`, `<TABLE>` are values you
  substitute, not secrets.
- **Logging**: when an operator drives one of these from a wrapper, log each significant
  event with `log_event routine-maintenance <task> T3 false <outcome> ...`. Canonical
  log paths:
  - Linux:   `/var/log/oracle-dba/routine-maintenance/routine-maintenance.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/routine-maintenance/routine-maintenance.log`
- **Approval gate (every section)**. Before any structural step, pass a real change
  ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token routine-maintenance <task-id> \
    ".claude/skills/oracle-dba/routine-maintenance/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill routine-maintenance -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/routine-maintenance/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`);
       maintenance window confirmed with stakeholders.
2. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME`, the container
       (CDB root vs PDB — 23ai is CDB-only), and the exact `<OWNER>.<OBJECT>`. Operating
       on the wrong object is the classic catastrophe.
3. [ ] **Fresh logical and/or physical safety net**: a guaranteed restore point
       (`backup-and-recovery` skill) AND/OR a Data Pump export of the affected
       table(s)/partition(s). Structural changes can lose data on a mistake.
       ```sql
       -- pin a rewind point first (see backup-and-recovery#restore_point):
       CREATE RESTORE POINT before_<task>_<date> GUARANTEE FLASHBACK DATABASE;
       ```
4. [ ] **Space**: confirm free space in the segment's tablespace (and any
       `UPDATE INDEXES`/auxiliary needs) — a MOVE/REBUILD can transiently need ~2x the
       segment size. Check `DBA_FREE_SPACE` / `DBA_SEGMENTS`.
5. [ ] **Dependencies captured**: local & global indexes, constraints (esp. FKs),
       triggers, MVs/MV logs, partition-wise jobs, and any `DBMS_SCHEDULER` jobs that
       touch the object. Record `DBA_INDEXES`, `DBA_CONSTRAINTS`, `DBA_TRIGGERS`.
6. [ ] **Workload window**: even "online" operations take locks at swap time and consume
       I/O/undo/temp. Schedule off-peak; confirm undo & temp headroom.
7. [ ] **Data Guard awareness**: run on the PRIMARY; the redo replays to standbys.
       Large MOVE/REBUILD generates substantial redo — confirm transport/apply headroom
       and that standby has space. Watch `V$DATAGUARD_STATS` apply lag during/after.
8. [ ] **Rollback/abort plan open** in front of you (each section has one).
9. [ ] **Capture current state for verification**: row counts, segment size, index
       status, and `DBMS_METADATA.GET_DDL` of the object before you touch it.
       ```sql
       SET LONG 200000 PAGESIZE 0
       SELECT DBMS_METADATA.GET_DDL('TABLE','<TABLE>','<OWNER>') FROM dual;
       ```

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Partition structural maintenance (DROP / SPLIT / MERGE / EXCHANGE) | [`#partition-structural`](#partition-structural) | `ALTER TABLE ... {DROP\|SPLIT\|MERGE\|EXCHANGE} PARTITION` |
| 2 | Index structural maintenance (DROP / UNUSABLE / partition-level rebuild) | [`#index-structural`](#index-structural) | `DROP INDEX`, `ALTER INDEX ... UNUSABLE / REBUILD PARTITION` |
| 3 | Segment / table reorganization & space reclamation | [`#segment-reorg`](#segment-reorg) | `DBMS_REDEFINITION`, `ALTER TABLE ... MOVE`, `SHRINK SPACE` |

---

<a id="partition-structural"></a>
## 1. Partition structural maintenance — TIER 3

**Anchor:** `#partition-structural` · **task-id:** `partition-structural`

### When it applies
Anything beyond an additive `ADD PARTITION` of an empty range partition: **DROP**
(removes a partition and its data), **SPLIT** (divides one partition into two; rebuilds
data + index entries), **MERGE** (combines partitions), **EXCHANGE** (swaps a partition
segment with a standalone table — the classic load/archive pattern). The T2
`partition_maintenance` script does `ADD` only and refuses these; they move/destroy data
and must be human-driven.

### Diagnostics first (read-only, safe via `dba_ai_conn`)
```sql
-- partition layout, type, interval, and per-partition rows/size:
SELECT pt.partitioning_type, pt.interval, pt.partition_count
FROM   dba_part_tables pt
WHERE  pt.owner='<OWNER>' AND pt.table_name='<TABLE>';

SELECT partition_name, partition_position, high_value, num_rows,
       (SELECT ROUND(SUM(bytes)/1048576,1) FROM dba_segments s
         WHERE s.owner='<OWNER>' AND s.segment_name='<TABLE>'
           AND s.partition_name=p.partition_name) AS mb
FROM   dba_tab_partitions p
WHERE  table_owner='<OWNER>' AND table_name='<TABLE>'
ORDER  BY partition_position;

-- local vs GLOBAL indexes (global indexes go UNUSABLE on partition DDL unless UPDATE INDEXES):
SELECT index_name, partitioning_type AS idx_part_type, locality
FROM   dba_part_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
SELECT index_name, status FROM dba_indexes
WHERE  table_owner='<OWNER>' AND table_name='<TABLE>';
```

### Decision branch — pick the operation
- **Archive/purge oldest range partition** → `DROP PARTITION` (or `TRUNCATE PARTITION`
  if you keep the empty partition). Data in that partition is **gone** afterwards.
- **Split a too-large / mis-bounded partition** → `SPLIT PARTITION`.
- **Combine adjacent small partitions** → `MERGE PARTITIONS`.
- **Bulk-load or archive a partition as a whole table** → `EXCHANGE PARTITION` (near-
  instant; only a data-dictionary swap when segments are structurally compatible).

### Pre-flight (in addition to the universal checklist)
- [ ] **EXPORT the target partition(s) first** (object-level safety net even with a
  restore point):
  ```bash
  # via the Data Pump path in the backup-and-recovery skill (wallet connect, no plaintext):
  expdp /@dba_ai_conn DIRECTORY=DATA_PUMP_DIR \
    TABLES=<OWNER>.<TABLE>:<PARTITION> DUMPFILE=pre_<task>_<date>.dmp LOGTIME=ALL
  ```
- [ ] Decide index strategy: add **`UPDATE INDEXES`** (maintains global indexes inline,
  longer but no UNUSABLE window) or accept that **GLOBAL** indexes go `UNUSABLE` and plan
  an immediate `REBUILD` (see `#index-structural`). **LOCAL** indexes are maintained
  automatically.

### Ordered commands — 19c AND 23ai

> Syntax below is **identical on 19c and 23ai**. The only delta: **23ai broadens
> online partition DDL** (more `ONLINE` variants / reduced locking). Where 23ai allows
> `ONLINE`, it is called out; on 19c omit `ONLINE` (the operation takes a brief
> exclusive lock at the structural change).

**1a. DROP PARTITION** (purge oldest data)
```sql
-- preview what you are about to remove:
SELECT partition_name, high_value, num_rows FROM dba_tab_partitions
WHERE  table_owner='<OWNER>' AND table_name='<TABLE>' AND partition_name='<PARTITION>';

ALTER TABLE <OWNER>.<TABLE> DROP PARTITION <PARTITION> UPDATE INDEXES;
-- 23ai also supports ... DROP PARTITION <P> ONLINE (concurrent DML); 19c: no ONLINE here.
```

**1b. SPLIT PARTITION**
```sql
-- split P_2026 at a boundary into two partitions:
ALTER TABLE <OWNER>.<TABLE>
  SPLIT PARTITION <PARTITION>
  AT (TO_DATE('2026-07-01','YYYY-MM-DD'))
  INTO (PARTITION <P_LOW>, PARTITION <P_HIGH>)
  UPDATE INDEXES;
-- 23ai: append ONLINE for concurrent DML. 19c: schedule a short maintenance lock.
```

**1c. MERGE PARTITIONS**
```sql
ALTER TABLE <OWNER>.<TABLE>
  MERGE PARTITIONS <P_A>, <P_B> INTO PARTITION <P_MERGED>
  UPDATE INDEXES;
-- 23ai: ONLINE supported; 19c: brief lock.
```

**1d. EXCHANGE PARTITION** (swap with a standalone table)
```sql
-- the exchange table must match column structure; build it first, load it, index it:
-- (validate structural compatibility before the swap)
ALTER TABLE <OWNER>.<TABLE>
  EXCHANGE PARTITION <PARTITION> WITH TABLE <OWNER>.<STAGING_TABLE>
  INCLUDING INDEXES WITHOUT VALIDATION
  UPDATE GLOBAL INDEXES;
-- WITHOUT VALIDATION is fast but you MUST be certain rows belong to the partition range,
-- else you corrupt the partition boundary. Use WITH VALIDATION if unsure (slower).
```

### Verification
```sql
-- partition set as expected:
SELECT partition_name, high_value, num_rows FROM dba_tab_partitions
WHERE  table_owner='<OWNER>' AND table_name='<TABLE>' ORDER BY partition_position;
-- no UNUSABLE indexes / index partitions:
SELECT index_name, status FROM dba_indexes
WHERE  table_owner='<OWNER>' AND table_name='<TABLE>' AND status='UNUSABLE';
SELECT index_name, partition_name, status FROM dba_ind_partitions
WHERE  index_owner='<OWNER>' AND status='UNUSABLE';
-- row count reconciles with your pre-change capture (DROP excepted, which removes rows):
SELECT COUNT(*) FROM <OWNER>.<TABLE>;
```

### Rollback / abort
- **Before commit of a failed/aborted DDL**: most single `ALTER TABLE ... PARTITION`
  statements are atomic — a failure rolls back automatically; re-check status and retry
  after fixing the cause.
- **After a wrong DROP/EXCHANGE**: there is no in-place undo. Recover via:
  - `FLASHBACK DATABASE TO RESTORE POINT before_<task>_<date>;` (T3 recovery — see the
    `backup-and-recovery` skill `#pitr`); OR
  - `impdp /@dba_ai_conn` of the partition dump you took in pre-flight; OR
  - for EXCHANGE, simply `EXCHANGE PARTITION ... WITH TABLE <STAGING_TABLE>` **back**.
- **UNUSABLE global indexes** after the DDL: rebuild them (see `#index-structural`):
  ```sql
  ALTER INDEX <OWNER>.<GLOBAL_INDEX> REBUILD ONLINE;
  ```

---

<a id="index-structural"></a>
## 2. Index structural maintenance — TIER 3

**Anchor:** `#index-structural` · **task-id:** `index-structural`

### When it applies
`DROP INDEX`, marking an index/partition `UNUSABLE`, or a **partition-level** rebuild —
i.e. anything the T2 `index_maintenance` script refuses (it handles only COALESCE /
whole-index `REBUILD ONLINE` on a **non-partitioned** index). DROP removes an access
path (can wreck plans); UNUSABLE disables enforcement/access; partition rebuild touches
one segment of a partitioned index.

### Diagnostics first (read-only via `dba_ai_conn`)
```sql
-- index definition, type, partitioning, status, and whether it backs a constraint:
SELECT i.index_name, i.index_type, i.uniqueness, i.partitioned, i.status,
       i.tablespace_name, i.degree
FROM   dba_indexes i
WHERE  i.owner='<OWNER>' AND i.index_name='<INDEX>';

-- a PK/UK constraint that DEPENDS on this index? Dropping the index may be blocked or
-- silently drop the constraint's enforcement — know this before you act:
SELECT c.constraint_name, c.constraint_type, c.status
FROM   dba_constraints c
WHERE  c.owner='<OWNER>' AND c.index_name='<INDEX>';

-- usage evidence before you drop (don't drop a hot index):
SELECT * FROM dba_index_usage WHERE name='<INDEX>';   -- 12.2+/19c/23ai
-- per-partition status for a partitioned index:
SELECT partition_name, status FROM dba_ind_partitions
WHERE  index_owner='<OWNER>' AND index_name='<INDEX>' ORDER BY partition_position;
```

### Decision branch
- **Reclaim/compact only** → NOT a structural op. Use the T2 `index_maintenance` script
  (`--action coalesce` or `rebuild`) on a non-partitioned index.
- **One partition of a partitioned index is UNUSABLE/bloated** → `REBUILD PARTITION`
  (below) — keep here, it is structural/partition-level.
- **Index truly unused / redundant** → `DROP INDEX` only after `DBA_INDEX_USAGE`
  confirms no use and you have its DDL captured to recreate it.
- **Bulk load coming** → make index `UNUSABLE`, load, then `REBUILD` (faster than
  maintaining the index during the load).

### Pre-flight (in addition to the universal checklist)
- [ ] **Capture the exact index DDL** so you can recreate it instantly:
  ```sql
  SET LONG 200000 PAGESIZE 0
  SELECT DBMS_METADATA.GET_DDL('INDEX','<INDEX>','<OWNER>') FROM dual;
  ```
- [ ] Confirm the index does **not** silently back a PK/UK you need to keep enforced.
- [ ] For partitioned indexes confirm LOCAL vs GLOBAL and the partition name(s).

### Ordered commands — 19c AND 23ai

> Identical syntax on both releases. **Always `ONLINE`** for rebuilds (EE) so DML is not
> blocked. 23ai adds `DROP INDEX ... ONLINE` (non-blocking drop); on 19c the drop takes a
> brief library-cache lock.

**2a. Partition-level rebuild** (one index partition)
```sql
ALTER INDEX <OWNER>.<INDEX> REBUILD PARTITION <INDEX_PARTITION> ONLINE PARALLEL 4;
ALTER INDEX <OWNER>.<INDEX> NOPARALLEL;   -- restore serial DML attribute
```

**2b. Make UNUSABLE then REBUILD around a bulk load**
```sql
ALTER INDEX <OWNER>.<INDEX> UNUSABLE;            -- whole index
-- ... run the bulk load ...
ALTER INDEX <OWNER>.<INDEX> REBUILD ONLINE PARALLEL 4;
ALTER INDEX <OWNER>.<INDEX> NOPARALLEL;
```

**2c. DROP INDEX** (last resort; have the DDL ready to recreate)
```sql
DROP INDEX <OWNER>.<INDEX>;                       -- 19c
-- 23ai non-blocking variant:
-- DROP INDEX <OWNER>.<INDEX> ONLINE;
```

### Verification
```sql
SELECT index_name, status FROM dba_indexes WHERE owner='<OWNER>' AND index_name='<INDEX>';
SELECT partition_name, status FROM dba_ind_partitions
WHERE  index_owner='<OWNER>' AND index_name='<INDEX>' AND status<>'USABLE';
-- after a DROP, confirm dependent constraints still behave as intended:
SELECT constraint_name, constraint_type, status FROM dba_constraints
WHERE  owner='<OWNER>' AND table_name='<TABLE>';
-- sanity: plans not regressed (spot-check a key query / V$SQL):
```

### Rollback / abort
- **Failed REBUILD**: the original index segment is untouched until the atomic swap — a
  failed ONLINE rebuild leaves the old index usable; fix cause and re-run.
- **Wrong DROP**: recreate from the captured DDL:
  ```sql
  -- paste the DBMS_METADATA.GET_DDL output captured in pre-flight, then:
  ALTER INDEX <OWNER>.<INDEX> NOPARALLEL;   -- if you built it parallel
  ```
- **UNUSABLE left behind**: `ALTER INDEX <OWNER>.<INDEX> REBUILD ONLINE;` (or per
  partition). If a PK/UK was disabled, re-enable with
  `ALTER TABLE <OWNER>.<TABLE> ENABLE CONSTRAINT <CONSTRAINT> [USING INDEX ...];`.

---

<a id="segment-reorg"></a>
## 3. Segment / table reorganization & space reclamation — TIER 3

**Anchor:** `#segment-reorg` · **task-id:** `segment-reorg`

### When it applies
Reclaiming space / de-fragmenting a table or segment: **online redefinition**
(`DBMS_REDEFINITION` — the gold standard, near-zero downtime), `ALTER TABLE ... MOVE`
(rebuilds the table; ONLINE on 12.2+/19c/23ai for heap tables), and `SHRINK SPACE`
(compacts rows below the high-water mark for ASSM segments with row movement enabled).
None is exposed as a T2 script — they are data-moving, generate heavy redo/undo, and can
invalidate dependent objects, so they are human-driven.

### Diagnostics first (read-only via `dba_ai_conn`)
```sql
-- is there reclaimable space? compare segment size vs actual data (needs Segment Advisor
-- or a manual estimate). Quick HWM/space sniff:
SELECT segment_name, ROUND(bytes/1048576,1) AS mb, blocks, extents
FROM   dba_segments WHERE owner='<OWNER>' AND segment_name='<TABLE>';

-- Segment Advisor recommendation (Diagnostic+Tuning Pack):
SELECT af.task_name, ao.attr1 AS segment, af.message, af.more_info
FROM   dba_advisor_findings af
       JOIN dba_advisor_objects ao ON ao.task_id=af.task_id AND ao.object_id=af.object_id
WHERE  ao.attr1 LIKE '<OWNER>.<TABLE>%';

-- tablespace must be ASSM for SHRINK; check segment space management:
SELECT tablespace_name, segment_space_management FROM dba_tablespaces;

-- dependents that will need recompiling / index rebuild after MOVE:
SELECT index_name, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
SELECT owner, name, type FROM dba_dependencies WHERE referenced_name='<TABLE>' AND referenced_owner='<OWNER>';
```

### Decision branch — pick the method
- **Near-zero downtime, busy table, can grant privileges** → **`DBMS_REDEFINITION`**
  (online; keeps the table available throughout; handles dependent objects via COPY).
- **Maintenance window available, simpler** → **`ALTER TABLE ... MOVE ONLINE`** (heap
  table; 12.2+/19c/23ai maintain indexes with `UPDATE INDEXES`).
- **Just trailing free space below HWM, ASSM + row movement** → **`SHRINK SPACE`**
  (lightest; no full rebuild). Use `SHRINK SPACE COMPACT` first if you want to split the
  compaction and the HWM move.

### Pre-flight (in addition to the universal checklist)
- [ ] Export the table (object-level net) and/or pin a guaranteed restore point.
- [ ] For `DBMS_REDEFINITION`: ensure the connected schema has the needed privileges
  (`EXECUTE` on `DBMS_REDEFINITION`, plus create-table/index in the schema). If a SYSDBA
  grant is required by site policy, the operator supplies it interactively.
- [ ] Confirm undo + temp + tablespace free space for a full copy of the segment.

### Ordered commands — 19c AND 23ai

> Syntax identical on both. 23ai improves online-DDL locking but the recipe is unchanged.

**3a. Online redefinition (`DBMS_REDEFINITION`)** — preferred for busy tables
```sql
-- 1) verify the table can be redefined online (by primary key here):
BEGIN
  DBMS_REDEFINITION.CAN_REDEF_TABLE(
    uname        => '<OWNER>',
    tname        => '<TABLE>',
    options_flag => DBMS_REDEFINITION.CONS_USE_PK);
END;
/
-- 2) create an empty interim table with the DESIRED storage/structure:
CREATE TABLE <OWNER>.<TABLE>_INT (... same columns, new tablespace/compression ...);
-- 3) start the redefinition (copies data; table stays online):
BEGIN
  DBMS_REDEFINITION.START_REDEF_TABLE(
    uname      => '<OWNER>', orig_table => '<TABLE>',
    int_table  => '<TABLE>_INT', options_flag => DBMS_REDEFINITION.CONS_USE_PK);
END;
/
-- 4) copy dependents (indexes, grants, triggers, constraints) to the interim table:
DECLARE n PLS_INTEGER;
BEGIN
  DBMS_REDEFINITION.COPY_TABLE_DEPENDENTS(
    '<OWNER>','<TABLE>','<TABLE>_INT',
    DBMS_REDEFINITION.CONS_ORIG_PARAMS, TRUE, TRUE, TRUE, TRUE, n);
  DBMS_OUTPUT.PUT_LINE('dependent errors='||n);
END;
/
-- 5) (optional, for long copies) keep the interim table current:
EXEC DBMS_REDEFINITION.SYNC_INTERIM_TABLE('<OWNER>','<TABLE>','<TABLE>_INT');
-- 6) finish: brief lock swaps the names atomically:
EXEC DBMS_REDEFINITION.FINISH_REDEF_TABLE('<OWNER>','<TABLE>','<TABLE>_INT');
-- 7) drop the now-old segment (was the original, now named _INT):
DROP TABLE <OWNER>.<TABLE>_INT PURGE;
```
Abort at any point before FINISH:
```sql
EXEC DBMS_REDEFINITION.ABORT_REDEF_TABLE('<OWNER>','<TABLE>','<TABLE>_INT');
DROP TABLE <OWNER>.<TABLE>_INT PURGE;   -- original table untouched
```

**3b. `ALTER TABLE ... MOVE ONLINE`** — window-based heap rebuild
```sql
ALTER TABLE <OWNER>.<TABLE> MOVE ONLINE
  TABLESPACE <NEW_OR_SAME_TS>
  UPDATE INDEXES;            -- keeps indexes USABLE (else they go UNUSABLE -> rebuild)
-- 19c & 23ai: ONLINE + UPDATE INDEXES maintains global/local indexes during the move.
```

**3c. `SHRINK SPACE`** — compact below HWM (ASSM + row movement)
```sql
ALTER TABLE <OWNER>.<TABLE> ENABLE ROW MOVEMENT;
ALTER TABLE <OWNER>.<TABLE> SHRINK SPACE COMPACT;   -- phase 1: compact rows (online)
ALTER TABLE <OWNER>.<TABLE> SHRINK SPACE;           -- phase 2: move HWM (brief lock)
ALTER TABLE <OWNER>.<TABLE> SHRINK SPACE CASCADE;   -- also shrink dependent segments/indexes
-- recompile any objects invalidated by row movement (use the T2 recompile task afterwards).
```

### Verification
```sql
-- reclaimed space (segment smaller / fewer extents):
SELECT segment_name, ROUND(bytes/1048576,1) AS mb, blocks, extents
FROM   dba_segments WHERE owner='<OWNER>' AND segment_name='<TABLE>';
-- indexes USABLE, dependents VALID:
SELECT index_name, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
SELECT object_name, object_type, status FROM dba_objects
WHERE  owner='<OWNER>' AND status='INVALID';     -- then run the T2 recompile task
-- row count matches the pre-change capture:
SELECT COUNT(*) FROM <OWNER>.<TABLE>;
-- Data Guard apply caught up after the redo burst:
SELECT name, value FROM v$dataguard_stats WHERE name IN ('transport lag','apply lag');
```

### Rollback / abort
- **`DBMS_REDEFINITION` before FINISH**: `ABORT_REDEF_TABLE` (above) — the original table
  was never replaced, so this is a clean, complete rollback. Drop the interim table.
- **`MOVE`/`SHRINK` failure mid-statement**: the statement is atomic and rolls back; the
  original segment remains. Re-check indexes; rebuild any left UNUSABLE.
- **Discovered wrong after commit**: restore via the guaranteed restore point
  (`FLASHBACK DATABASE TO RESTORE POINT before_<task>_<date>;` — T3 recovery in the
  `backup-and-recovery` skill) or `impdp` the pre-flight export. There is no in-place
  undo of a committed reorganization.
- **Invalid objects afterward**: run the T2 `recompile_invalid` task to re-derive them.

---

## After ANY runbook here

1. Run the T2 **`recompile_invalid`** task to clear any objects invalidated by the DDL.
2. Re-run the T1 **`health_check`** report and confirm `invalid_objects=0`, no UNUSABLE
   indexes, and Data Guard apply lag back to baseline.
3. Log completion: `log_event routine-maintenance <task-id> T3 false ok -- "<summary>"`.
4. Keep the guaranteed restore point only as long as needed, then drop it via the
   `backup-and-recovery` `restore_point drop` flow (frees pinned flashback space).
