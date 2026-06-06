# Oracle DBA - Advanced Features: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (STRUCTURAL / HIGH-BLAST / HA-IMPACTING).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these operations. By design. The
>   T2 wrappers in `scripts/` deliberately STOP and point here when asked to do the
>   structural variant (heap->partitioned, HCC bulk segment rewrite, IM pool sizing,
>   sharding deploy).
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell)
>   from `_common/scripts/lib.{sh,ps1}`.
> - The intended workflow is: **a human operator reads the runbook, completes the
>   pre-flight checklist, obtains an approval token, then runs the exact commands
>   below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not run DDL, do not move segments, do not restart
> the instance, do not deploy a shard topology.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`** (e.g. an instance restart for IM pool sizing).
  When SYSDBA is required, the operator supplies that privileged connection
  **interactively** — it is never the default and never auto-executed.
- **Host operations** (GDSCTL, `srvctl`, `gsm`, an instance `STARTUP`/`SHUTDOWN`,
  online redefinition driven from a host script) **cannot go through SQLcl MCP**
  (MCP restrict level 4 blocks host ops). They run on the host by a human under the
  Oracle software owner, with the Oracle Wallet in scope.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv,
  env, files, or these runbooks. Placeholders like `<PDB_NAME>`, `<OWNER>`,
  `<TABLE>` are values you substitute, not secrets.
- **Logging**: when an operator drives one of these procedures from a wrapper, log
  each significant event with
  `log_event advanced-features <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/advanced-features/advanced-features.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/advanced-features/advanced-features.log`
- **Approval gate (every section)**. Before any structural step, the operator must
  pass a real change ticket. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token advanced-features <task-id> \
    ".claude/skills/oracle-dba/advanced-features/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill advanced-features -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/advanced-features/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`)
  is rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, Enterprise
  Edition, single-instance **and** Data Guard, on-prem. Per-version deltas are called
  out inline and summarised in `references/version-notes.md`.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance window confirmed with stakeholders (some steps need quiet time or
       a restart).
2. [ ] **Licensing confirmed**: HCC needs Oracle-qualified storage; Database In-Memory,
       Advanced Compression, Partitioning, and Sharding each require their option/feature
       to be licensed. Verify with `DBA_FEATURE_USAGE_STATISTICS` / `V$OPTION` and your
       license records BEFORE enabling anything that increments usage.
3. [ ] **Fresh, verified backup** exists for the object/tablespace/database you are about
       to restructure (a segment MOVE, partition conversion, or sharding deploy is hard to
       reverse cheaply). Confirm via the backup-and-recovery skill
       (`scripts/checks/check_backup_status.sh`).
4. [ ] **Space confirmed**: a segment MOVE / online redefinition needs ~2x the segment
       size transiently (old + new copy + indexes). Check the target tablespace and
       (if used) the FRA/undo headroom.
5. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / `$CDB`, PDB
       name, host. Restructuring the wrong object/DB is the classic catastrophe.
6. [ ] **Data Guard awareness**: structural DDL and `ALTER SYSTEM ... SCOPE=SPFILE`
       changes replicate to physical standbys via redo; an instance restart for IM pool
       sizing must be coordinated with the DG role (do not restart the primary blindly).
       Standby apply must be healthy first.
7. [ ] **Multitenant scope**: identify whether the object lives in the **CDB root** or a
       **PDB**. 19c+ is CDB-by-default; **23ai is CDB-only** (no non-CDB). `ALTER SYSTEM`
       parameter scope (CDB vs PDB) matters for IM and Result Cache.
8. [ ] **Application impact**: an online MOVE/redefinition is online but consumes I/O and
       may invalidate cursors/recompile dependents; plan for the load. A partition DROP or
       sharding chunk move can change data placement.
9. [ ] **Rollback/abort plan from this section open in front of you** before you start.

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | HCC bulk segment rewrite (MOVE / online redefinition) | [`#hcc-bulk-move`](#hcc-bulk-move) | rewrite EXISTING rows into HCC columnar format |
| 2 | Database In-Memory pool sizing (INMEMORY_SIZE / SGA, restart) | [`#inmemory-pool`](#inmemory-pool) | grow/shrink the IM column store; instance restart |
| 3 | Heap → partitioned table conversion | [`#partition-convert`](#partition-convert) | convert a non-partitioned table to partitioned |
| 4 | Partitioning strategy design (L3 design) | [`#partition-strategy`](#partition-strategy) | choose key/method/interval/subpartition/ILM |
| 5 | Oracle Sharding setup & management | [`#sharding`](#sharding) | GDSCTL/GSM deploy, chunks, scale-out |
| 6 | Database In-Memory enablement design (L3 design) | [`#inmemory-design`](#inmemory-design) | what to populate, sizing model, DG/ADO |

---

<a id="hcc-bulk-move"></a>
## 1. HCC bulk segment rewrite (MOVE / online redefinition) — TIER 3

**Anchor:** `#hcc-bulk-move` · **task-id:** `hcc-bulk-move`

### When it applies
You have already set the HCC **attribute** (via `scripts/hcc_compression.sh set-attribute`,
T2) so FUTURE direct-path loads compress — but you want to **rewrite the EXISTING rows**
of a large cold/archive table or partition into columnar format. That is a full segment
rewrite (heavy I/O, ~2x transient space, dependent-object invalidation), hence TIER 3.

> Prerequisite reality check: HCC only **physically** compresses on Oracle-qualified
> storage (Exadata, ExaCC, ZFS Storage Appliance, qualified arrays). On other storage the
> MOVE succeeds but stores rows in a non-HCC format. Run
> `scripts/hcc_compression.sh eligibility` first; if `exadata_cells=0`, do **not** spend a
> maintenance window on a MOVE that will not compress.

### Pre-flight checklist (in addition to the universal list)
- [ ] HCC attribute already set to the intended level (`DBA_TABLES.COMPRESS_FOR` shows
      `QUERY LOW|QUERY HIGH|ARCHIVE LOW|ARCHIVE HIGH`).
- [ ] Storage is HCC-qualified (eligibility report shows Exadata cells / qualified array).
- [ ] Target table/partition is **cold** (HCC is poor for tables under heavy DML; updates
      to HCC rows migrate them to lower compression and can bloat). Confirm low recent DML
      via `DBA_TAB_MODIFICATIONS`.
- [ ] ~2x segment free space in the tablespace; check `DBA_SEGMENTS` for the size.
- [ ] Decide online vs offline: `MOVE ONLINE` (19c+) keeps the table available and indexes
      valid; offline `MOVE` is faster but locks the segment.
- [ ] Approval token. Gate: `require_approval_token advanced-features hcc-bulk-move ...#hcc-bulk-move`.

### Assess (read-only, safe — via dba_ai_conn)
```sql
ALTER SESSION SET NLS_DATE_FORMAT='YYYY-MM-DD HH24:MI:SS';
-- current attribute + size + recent DML for the candidate
SELECT owner, table_name, compression, compress_for FROM dba_tables
 WHERE owner='<OWNER>' AND table_name='<TABLE>';
SELECT ROUND(SUM(bytes)/1048576,1) seg_mb FROM dba_segments
 WHERE owner='<OWNER>' AND segment_name='<TABLE>';
SELECT inserts, updates, deletes, timestamp FROM dba_tab_modifications
 WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
-- index inventory (you will rebuild/validate after an offline move)
SELECT index_name, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
```

### Execution (STRUCTURAL — only after token accepted)
> 19c and 23ai: **identical** `MOVE ... COMPRESS FOR` syntax. SYSDBA not required; the
> table owner / a user with ALTER is sufficient (supply via `dba_ai_conn` privileges, or
> run as the owner).

**A) Whole table, ONLINE (preferred — stays available, globals stay valid):**
```sql
ALTER TABLE "<OWNER>"."<TABLE>" MOVE ONLINE COLUMN STORE COMPRESS FOR QUERY HIGH;
-- (substitute QUERY LOW | ARCHIVE LOW | ARCHIVE HIGH as set in the attribute)
```

**B) One partition at a time (large partitioned table — do oldest/coldest first):**
```sql
ALTER TABLE "<OWNER>"."<TABLE>" MOVE PARTITION "<PART>" ONLINE
  COLUMN STORE COMPRESS FOR ARCHIVE HIGH UPDATE INDEXES;
```

**C) Offline MOVE (faster, but locks; only in a true outage window):**
```sql
ALTER TABLE "<OWNER>"."<TABLE>" MOVE COLUMN STORE COMPRESS FOR QUERY HIGH;
-- offline MOVE marks GLOBAL indexes UNUSABLE -> rebuild them afterwards:
--   ALTER INDEX "<OWNER>"."<IDX>" REBUILD;   -- or REBUILD ONLINE
```
> For very large tables prefer **`DBMS_REDEFINITION`** online redefinition (handles
> dependents, lets you also re-partition in the same pass). Outline:
> ```sql
> BEGIN DBMS_REDEFINITION.CAN_REDEF_TABLE('<OWNER>','<TABLE>',
>   DBMS_REDEFINITION.CONS_USE_ROWID); END;
> /
> -- create interim table WITH the HCC clause, START_REDEF_TABLE, COPY_TABLE_DEPENDENTS,
> -- (optional SYNC_INTERIM_TABLE), FINISH_REDEF_TABLE. See #partition-convert for the
> -- full DBMS_REDEFINITION pattern (the same flow applies, swapping the storage clause).
> ```

### Verification
```sql
SELECT compression, compress_for FROM dba_tables WHERE owner='<OWNER>' AND table_name='<TABLE>';
-- segment should be smaller; confirm HCC actually took (not silent fallback):
SELECT ROUND(SUM(bytes)/1048576,1) seg_mb FROM dba_segments
 WHERE owner='<OWNER>' AND segment_name='<TABLE>';
-- per-block compression type proof (sample a rowid):
-- SELECT DBMS_COMPRESSION.GET_COMPRESSION_TYPE('<OWNER>','<TABLE>','<rowid>') FROM dual;
SELECT index_name, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>' AND status<>'VALID';
```
- [ ] `compress_for` reflects the chosen level; segment size dropped as expected.
- [ ] All indexes `VALID` (rebuild any `UNUSABLE` after an offline move).
- [ ] `log_event advanced-features hcc-bulk-move T3 false ok ...`;
      `emit_metric advanced-features hcc-bulk-move T3 false seg_mb_after <n>`.

### Rollback / abort guidance
- `MOVE` writes a **new** segment and swaps at the end; if it errors mid-way the original
  segment is intact — fix the cause (space, lock) and re-run. The attribute can be cleared
  with `ALTER TABLE ... NOCOMPRESS` and a fresh `MOVE` to de-compress.
- To fully revert: `ALTER TABLE "<OWNER>"."<TABLE>" MOVE ONLINE NOCOMPRESS;` (rewrites rows
  back to uncompressed — another ~2x-space operation).
- If HCC did **not** compress (storage not qualified): there is nothing to "roll back"
  except the wasted window — clear the attribute and stop; HCC is not viable here.

---

<a id="inmemory-pool"></a>
## 2. Database In-Memory pool sizing (INMEMORY_SIZE / SGA, restart) — TIER 3

**Anchor:** `#inmemory-pool` · **task-id:** `inmemory-pool`

### When it applies
You need to **create or resize the IM column store** (`INMEMORY_SIZE`) — e.g. the T2
`inmemory_object.sh enable` precheck failed because `INMEMORY_SIZE=0`, or the pool is too
small to populate the working set. This is TIER 3 because **`INMEMORY_SIZE` is largely
static**: increasing it (and the enclosing `SGA_TARGET`/`SGA_MAX_SIZE`) generally requires
an **instance restart**, which is an availability event and must be DG-coordinated.

> 23ai (and 19c with the dynamic-IM enhancement) allow **increasing** `INMEMORY_SIZE`
> dynamically up to `SGA_MAX_SIZE` headroom via `ALTER SYSTEM ... SCOPE=BOTH` without a
> restart; **decreasing** it still needs a restart. Confirm on your release before
> assuming the dynamic path (see version-notes).

### Pre-flight checklist (plus universal list)
- [ ] Database In-Memory option **licensed** (`V$OPTION` WHERE PARAMETER='In-Memory Column Store').
- [ ] Decide the target `INMEMORY_SIZE` from the working set: sum the expected in-memory
      footprint of the objects you will populate (use `DBMS_INMEMORY_ADMIN` /
      `compression advisor` estimates, or `V$IM_SEGMENTS.inmemory_size` from a pilot).
      Minimum is 100 MB.
- [ ] `SGA_MAX_SIZE` has headroom for the new pool (IM store is carved from the SGA but is
      NOT part of the automatically-managed SGA components — it is a fixed reservation).
      Verify host RAM and any `MEMORY_TARGET` interactions (ASMM/AMM caveats below).
- [ ] **Restart window** agreed (unless using the 23ai dynamic-increase path). For Data
      Guard, plan the restart on the role that the window allows; do not restart the
      primary without failing over or accepting the outage.
- [ ] Approval token. Gate: `require_approval_token advanced-features inmemory-pool ...#inmemory-pool`.

### Assess (read-only, safe — via dba_ai_conn)
```sql
SELECT name, value FROM v$parameter
 WHERE name IN ('inmemory_size','sga_target','sga_max_size','memory_target','memory_max_target');
SELECT pool, ROUND(alloc_bytes/1073741824,2) alloc_gb,
            ROUND(used_bytes /1073741824,2) used_gb, populate_status
  FROM v$inmemory_area;
SELECT * FROM v$option WHERE parameter='In-Memory Column Store';   -- VALUE=TRUE if licensed/enabled
```

### Execution (STRUCTURAL / RESTART — token required; SYSDBA interactive)
> AMM caveat: if `MEMORY_TARGET` is set (Automatic Memory Management), `INMEMORY_SIZE`
> cannot be set — first migrate to ASMM (`MEMORY_TARGET=0`, set `SGA_TARGET`/`PGA_AGGREGATE_TARGET`)
> in the same restart. AMM + IM are incompatible.

**A) Static path (19c default; any decrease) — needs a restart:**
```sql
-- AS SYSDBA (interactive). Ensure SGA_MAX_SIZE >= SGA_TARGET + new INMEMORY_SIZE.
ALTER SYSTEM SET sga_max_size = 32G   SCOPE=SPFILE;          -- if it must grow
ALTER SYSTEM SET inmemory_size = 8G   SCOPE=SPFILE;
-- (if migrating off AMM in the same pass:)
-- ALTER SYSTEM SET memory_target = 0          SCOPE=SPFILE;
-- ALTER SYSTEM SET sga_target    = 24G        SCOPE=SPFILE;
SHUTDOWN IMMEDIATE;
STARTUP;
```

**B) Dynamic increase path (23ai / 19c dynamic-IM) — no restart, increase only:**
```sql
-- AS SYSDBA. Works only when increasing and within SGA_MAX_SIZE headroom.
ALTER SYSTEM SET inmemory_size = 8G SCOPE=BOTH;
-- decreasing still requires the static restart path (A).
```

**Then (re)populate** the intended objects (the per-object attribute is the T2 wrapper):
```sql
-- via dba_ai_conn / scripts/inmemory_object.sh enable (T2) once the pool exists:
-- ALTER TABLE "<OWNER>"."<TABLE>" INMEMORY MEMCOMPRESS FOR QUERY PRIORITY HIGH;
EXEC DBMS_INMEMORY.POPULATE('<OWNER>','<TABLE>');   -- force immediate population if desired
```

### Verification
```sql
SELECT value FROM v$parameter WHERE name='inmemory_size';        -- new size
SELECT pool, ROUND(alloc_bytes/1073741824,2) alloc_gb, ROUND(used_bytes/1073741824,2) used_gb,
            populate_status FROM v$inmemory_area;                 -- pool allocated
SELECT owner, segment_name, populate_status, bytes, inmemory_size
  FROM v$im_segments ORDER BY inmemory_size DESC FETCH FIRST 20 ROWS ONLY;  -- populated
SELECT open_mode, database_role FROM v$database;                 -- after restart: READ WRITE / role
```
- [ ] `INMEMORY_SIZE` is the target; `V$INMEMORY_AREA` shows the pool allocated.
- [ ] Intended segments reach `populate_status=COMPLETED`.
- [ ] Instance reopened cleanly (path A); DG apply resumed if applicable.
- [ ] `log_event advanced-features inmemory-pool T3 false ok inmemory_size=<n> ...`.

### Rollback / abort guidance
- **Before the restart** (path A) the change is only in the SPFILE — abort by re-setting
  the parameters to their prior values (`SCOPE=SPFILE`) and NOT restarting, or restart
  having reverted.
- **After the restart**, to remove the IM store: `ALTER SYSTEM SET inmemory_size=0
  SCOPE=SPFILE;` then restart (decrease needs a restart). Per-object `INMEMORY` attributes
  remain set but become inert with no pool — clear them with `NO INMEMORY` if desired.
- If the instance **fails to start** after a sizing change (oversized SGA vs host RAM):
  `STARTUP` will error; start `NOMOUNT` from a pfile with corrected values, fix the SPFILE,
  restart. This is why you snapshot the SPFILE in pre-flight.

---

<a id="partition-convert"></a>
## 3. Heap → partitioned table conversion — TIER 3

**Anchor:** `#partition-convert` · **task-id:** `partition-convert`

### When it applies
Convert an existing **non-partitioned (heap) table** into a **partitioned** table. The
T2 `scripts/partition_maint.sh` only maintains partitions on already-partitioned tables;
the conversion is a full-segment rewrite that touches every dependent (indexes, triggers,
grants, FKs, MVs) — TIER 3.

Two routes:
- **3A. `ALTER TABLE ... MODIFY PARTITION BY ... ONLINE`** (12.2+; the simplest path).
- **3B. `DBMS_REDEFINITION`** online redefinition (most control; use when you also change
  storage/compression or when the simple MODIFY cannot express your scheme).

### Pre-flight checklist (plus universal list)
- [ ] Partitioning option **licensed** (it is included in EE).
- [ ] **Partition scheme decided** (see `#partition-strategy` — do that design first):
      method (RANGE/LIST/HASH/INTERVAL/composite), partition KEY, bounds/interval.
- [ ] ~2x segment free space; window for the rewrite I/O. Note all dependent objects:
      ```sql
      SELECT index_name, uniqueness, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
      SELECT constraint_name, constraint_type FROM dba_constraints WHERE owner='<OWNER>' AND table_name='<TABLE>';
      SELECT trigger_name FROM dba_triggers WHERE table_owner='<OWNER>' AND table_name='<TABLE>';
      ```
- [ ] Approval token. Gate: `require_approval_token advanced-features partition-convert ...#partition-convert`.

### Execution (STRUCTURAL — token required)
> 19c and 23ai: both routes supported and identical in syntax. 23ai adds more online
> conversion flexibility but the forms below work on both.

**3A. One-statement online MODIFY (preferred when it fits):**
```sql
-- Example: convert heap SALES.FACT to monthly INTERVAL RANGE on SALE_DATE, keeping it online.
ALTER TABLE "SALES"."FACT" MODIFY
  PARTITION BY RANGE (SALE_DATE)
  INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  ( PARTITION P_SEED VALUES LESS THAN (TO_DATE('2025-01-01','YYYY-MM-DD')) )
  ONLINE
  UPDATE INDEXES;     -- keeps local/global indexes valid; you can also redefine index locality here
```
Composite / LIST / HASH variants use the same `MODIFY PARTITION BY ...` shape, e.g.:
```sql
-- LIST:
-- ALTER TABLE ... MODIFY PARTITION BY LIST (REGION)
--   (PARTITION P_WEST VALUES ('WEST','SW'), PARTITION P_DEFAULT VALUES (DEFAULT)) ONLINE;
-- HASH:
-- ALTER TABLE ... MODIFY PARTITION BY HASH (CUST_ID) PARTITIONS 8 ONLINE;
```

**3B. DBMS_REDEFINITION (full control — also lets you re-compress / re-store):**
```sql
-- 1) eligibility
BEGIN DBMS_REDEFINITION.CAN_REDEF_TABLE('<OWNER>','<TABLE>',
  DBMS_REDEFINITION.CONS_USE_ROWID); END;
/
-- 2) create the INTERIM table already partitioned the way you want (and any HCC/IM clause)
CREATE TABLE "<OWNER>"."<TABLE>_INT" ( ...same columns... )
  PARTITION BY RANGE (<KEY>) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  ( PARTITION P_SEED VALUES LESS THAN (TO_DATE('2025-01-01','YYYY-MM-DD')) );
-- 3) start (rowid mode when no PK suitable; prefer CONS_USE_PK when a PK exists)
BEGIN DBMS_REDEFINITION.START_REDEF_TABLE('<OWNER>','<TABLE>','<TABLE>_INT',
  options_flag => DBMS_REDEFINITION.CONS_USE_ROWID); END;
/
-- 4) copy dependents (indexes, triggers, constraints, grants), capturing any errors
DECLARE n PLS_INTEGER; BEGIN
  DBMS_REDEFINITION.COPY_TABLE_DEPENDENTS('<OWNER>','<TABLE>','<TABLE>_INT',
    DBMS_REDEFINITION.CONS_ORIG_PARAMS, TRUE, TRUE, TRUE, TRUE, n);
  DBMS_OUTPUT.PUT_LINE('copy errors='||n);
END;
/
-- 5) (optional, during a long copy) keep interim in sync
BEGIN DBMS_REDEFINITION.SYNC_INTERIM_TABLE('<OWNER>','<TABLE>','<TABLE>_INT'); END;
/
-- 6) finish (brief lock to swap names)
BEGIN DBMS_REDEFINITION.FINISH_REDEF_TABLE('<OWNER>','<TABLE>','<TABLE>_INT'); END;
/
-- 7) drop the interim (now the OLD heap segment)
DROP TABLE "<OWNER>"."<TABLE>_INT" PURGE;
```

### Verification
```sql
SELECT partitioning_type, interval, partition_count FROM dba_part_tables
 WHERE owner='<OWNER>' AND table_name='<TABLE>';
SELECT partition_name, high_value FROM dba_tab_partitions
 WHERE table_owner='<OWNER>' AND table_name='<TABLE>' ORDER BY partition_position;
SELECT index_name, status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>' AND status<>'VALID';
SELECT COUNT(*) FROM "<OWNER>"."<TABLE>";   -- row count matches pre-conversion count
```
- [ ] Table is partitioned as designed; row count preserved; all indexes/constraints VALID.
- [ ] Application smoke test passes (partition pruning visible in plans for key queries).
- [ ] `log_event advanced-features partition-convert T3 false ok ...`.

### Rollback / abort guidance
- **3A MODIFY ONLINE**: abort by `ALTER TABLE ... DROP OPERATION` is not available —
  instead, if it errors it rolls back automatically (original heap intact). If it
  completed but is wrong, you must convert again or restore from the pre-flight backup.
- **3B DBMS_REDEFINITION**: before `FINISH_REDEF_TABLE`, abort cleanly with
  `DBMS_REDEFINITION.ABORT_REDEF_TABLE('<OWNER>','<TABLE>','<TABLE>_INT');` then
  `DROP TABLE <TABLE>_INT PURGE;` — the original table is untouched. After FINISH, the
  swap is done; revert by redefining back or restoring the backup.
- Always keep the pre-flight backup until the application has validated the converted table.

---

<a id="partition-strategy"></a>
## 4. Partitioning strategy design (L3 design) — TIER 3 (design gate)

**Anchor:** `#partition-strategy` · **task-id:** `partition-strategy`

### When it applies
Before any conversion (`#partition-convert`) or new large-table design: decide **whether**
to partition and **how**. This is a design decision (no automation), gated so it is done
deliberately and recorded against a change ticket. Output is a documented scheme, not a DDL.

### Decision framework
1. **Why partition?** Pick the dominant driver — they imply different schemes:
   - *Manageability / data lifecycle* (roll-off old data, tiered storage/ILM) → **RANGE**
     (usually INTERVAL on a date key) so you can `DROP`/`TRUNCATE` or compress old partitions.
   - *Query performance via pruning* → partition on the column(s) most queries filter on.
   - *DML/contention spread* (insert hot-spot) → **HASH** on a high-cardinality key.
   - *Discrete categories* (region, status) → **LIST**.
2. **Method matrix:**
   | Need | Method |
   |------|--------|
   | Time-series, auto-extend, roll-off | RANGE + INTERVAL |
   | Even spread, no natural range | HASH (power-of-2 partition count) |
   | Bounded discrete values | LIST (with a DEFAULT partition) |
   | Two orthogonal axes (e.g. date × region) | Composite RANGE-LIST / RANGE-HASH |
   | Partition by a parent's key | REFERENCE partitioning |
   | Partition by a virtual/derived value | virtual-column partitioning |
3. **Key choice**: high enough cardinality to balance partitions, present in the common
   WHERE/JOIN predicates, and stable (avoid keys that cause row movement on update unless
   `ENABLE ROW MOVEMENT` is acceptable).
4. **Index locality**: prefer **LOCAL** indexes (partition-aligned, cheap maintenance);
   keep **GLOBAL** only where a non-prefixed unique constraint demands it. Plan
   `UPDATE INDEXES` / `UPDATE GLOBAL INDEXES` for maintenance ops.
5. **Subpartitioning**: only add a second level when one axis cannot satisfy both pruning
   and manageability (composite). It multiplies segment count — do not over-partition.
6. **ILM / storage tiering**: combine with `#hcc-bulk-move` (compress cold partitions) and
   Automatic Data Optimization (ADO) policies (`ALTER TABLE ... ILM ADD POLICY ...`) to age
   data Hot→Warm→Cold automatically.
7. **Sizing sanity**: target partitions large enough to matter (avoid thousands of tiny
   partitions) but small enough to roll off; a few hundred MB to low-GB per partition is a
   common sweet spot for time-series.

### Read-only inputs (via dba_ai_conn)
```sql
-- candidate keys: cardinality + null-ness
SELECT column_name, num_distinct, num_nulls FROM dba_tab_columns
 WHERE owner='<OWNER>' AND table_name='<TABLE>' ORDER BY num_distinct DESC;
-- actual predicates hitting the table (drive key choice from the workload)
SELECT sql_id, executions, sql_text FROM v$sql
 WHERE UPPER(sql_text) LIKE '%<TABLE>%' ORDER BY executions DESC FETCH FIRST 30 ROWS ONLY;
-- current size + growth (drives RANGE width / interval)
SELECT ROUND(SUM(bytes)/1073741824,2) gb FROM dba_segments WHERE owner='<OWNER>' AND segment_name='<TABLE>';
```

### Output / deliverable
- [ ] A recorded scheme: method, key(s), bounds/interval, index locality, compression/ILM
      plan, and the chosen conversion route (`#partition-convert` 3A or 3B).
- [ ] `log_event advanced-features partition-strategy T3 false ok method=<...> key=<...>`.

### Rollback / abort guidance
- Design only — nothing to roll back. The implementation gate is `#partition-convert`,
  which has its own backup/abort plan. A wrong scheme is "rolled back" by re-designing and
  re-converting; that cost is exactly why this design gate exists.

---

<a id="sharding"></a>
## 5. Oracle Sharding setup & management — TIER 3

**Anchor:** `#sharding` · **task-id:** `sharding`

### When it applies
Stand up or manage an **Oracle Sharding** topology — a shard catalog, shard directors
(GSM), shard databases, sharded/duplicated tables, and chunk distribution — or scale it
(add/remove shards, move chunks). This is **host-level** (GDSCTL / `gsm` / `srvctl`),
cannot go through SQLcl MCP, is structural and HA-impacting, and is multi-step — TIER 3.
The T1 `scripts/checks/check_sharding.sh` only INSPECTS an existing topology.

### Pre-flight checklist (plus universal list)
- [ ] Sharding architecture **designed**: sharding method (**system-managed** consistent-hash,
      **user-defined** range/list, or **composite**), replication (Data Guard or Active DG, or
      Oracle GoldenGate), number of shards/shard-groups, regions, and the **sharding key**
      (chosen for even distribution and to keep related rows co-located in a table family).
- [ ] Hosts provisioned: catalog DB host, ≥1 shard director (GSM) host, shard DB hosts —
      all same Oracle version (19c **or** 23ai across the fleet), networking/listeners up,
      wallets in place (credentials from the wallet; never plaintext on GDSCTL lines).
- [ ] Connectivity: TNS/onsnet between catalog, GSMs and shards; ports for GSM open.
- [ ] Approval token. Gate: `require_approval_token advanced-features sharding ...#sharding`.

### Execution (STRUCTURAL / HOST — token required; run by a human on the hosts)
> 19c and 23ai: GDSCTL flow is the same shape. **23ai** adds RAFT-based replication
> (replication unit / native replication) as an alternative to Data Guard for shard HA, and
> simplifies some `DEPLOY` steps — confirm against your release docs (version-notes). The
> classic Data-Guard-replicated flow below works on both.

**A) Create the shard catalog (on the catalog DB host):**
```text
# As the GSM/catalog admin (wallet-backed). Example: system-managed sharding, DG replication.
gdsctl
GDSCTL> create shardcatalog -database <catcdb_host>:<port>/<catalog_service> \
          -user gsmcatuser  -sdb <sdb_name> -region region1,region2 \
          -shardspace shardspace1
# credentials prompt interactively or resolve from the wallet; NEVER inline a password.
```

**B) Add and start shard directors (GSM):**
```text
GDSCTL> add gsm -gsm sharddirector1 -listener <port> -catalog <catcdb_host>:<port>/<catalog_service> -region region1
GDSCTL> start gsm -gsm sharddirector1
GDSCTL> add gsm -gsm sharddirector2 -listener <port> -catalog <catcdb_host>:<port>/<catalog_service> -region region2
GDSCTL> start gsm -gsm sharddirector2
```

**C) Register hosts, add shards, deploy:**
```text
GDSCTL> add credential -credential oracle_cred -osaccount oracle -ospassword *   # wallet-backed
GDSCTL> add invitednode <shardhost1>
GDSCTL> create shard -shardgroup primary_shardgroup -destination <shardhost1> -credential oracle_cred
GDSCTL> create shard -shardgroup primary_shardgroup -destination <shardhost2> -credential oracle_cred
GDSCTL> deploy                                  # provisions shard DBs + sets up replication
GDSCTL> add service -service oltp_rw_svc -role primary
GDSCTL> start service -service oltp_rw_svc
GDSCTL> config shard                            # list shards + status
```

**D) Create sharded & duplicated tables (in-DB, via dba_ai_conn on the SHARD CATALOG):**
```sql
-- root table of a table family, sharded by the sharding key:
CREATE SHARDED TABLE customers (
  cust_id   NUMBER NOT NULL,
  name      VARCHAR2(100),
  CONSTRAINT pk_customers PRIMARY KEY (cust_id))
PARTITION BY CONSISTENT HASH (cust_id) PARTITIONS AUTO TABLESPACE SET ts1;
-- child sharded by reference (co-located with its parent):
CREATE SHARDED TABLE orders (
  order_id NUMBER NOT NULL, cust_id NUMBER NOT NULL, amount NUMBER,
  CONSTRAINT pk_orders PRIMARY KEY (cust_id, order_id),
  CONSTRAINT fk_orders FOREIGN KEY (cust_id) REFERENCES customers(cust_id))
PARTITION BY REFERENCE (fk_orders);
-- small reference data replicated to every shard:
CREATE DUPLICATED TABLE product_ref ( prod_id NUMBER PRIMARY KEY, descr VARCHAR2(200) );
```

**E) Manage / scale (examples):**
```text
GDSCTL> add shard -shardgroup primary_shardgroup -connect <newshardhost> -credential oracle_cred ; deploy   # scale out
GDSCTL> move chunk -chunk <id> -source <shard_a> -target <shard_b>      # rebalance
GDSCTL> split chunk -chunk <id>                                          # split a hot chunk
GDSCTL> config chunks ; config shard                                     # inspect distribution
```

### Verification
```text
GDSCTL> config                       # overall topology
GDSCTL> config shard                 # each shard Status=Ok, State=Deployed
GDSCTL> config chunks                # chunks balanced across shards
GDSCTL> databases                    # all shards available; replication healthy
```
```sql
-- on the catalog, via dba_ai_conn (read-only) -- mirrors scripts/checks/check_sharding.sh:
SELECT name, status, region, shard_group FROM gsmadmin_internal.database ORDER BY shard_group, name;
SELECT a.name, COUNT(*) chunks FROM gsmadmin_internal.chunks c
  JOIN gsmadmin_internal.database a ON a.database_num=c.target_database_num GROUP BY a.name;
```
- [ ] All shards `Deployed/Ok`; chunks balanced; sharded/duplicated tables created; the
      global service routes reads/writes correctly.
- [ ] `log_event advanced-features sharding T3 false ok shards=<n> ...`.

### Rollback / abort guidance
- A failed `deploy` can be re-run after fixing the offending host/credential — GDSCTL is
  largely idempotent at the topology level (`config shard` shows what deployed).
- **Removing a shard** (`GDSCTL> remove shard`) requires moving its chunks off first
  (`move chunk`), or you lose that data range — never remove a shard that still owns chunks.
- Tearing down the whole SDB is a deliberate decommission (separate change): stop services,
  `delete shard`, remove GSMs, drop the catalog — coordinate with the decommissioning runbook.
- Replication (DG/RAFT) health is part of shard HA: a shard whose standby is broken is a
  single point of failure — fix replication before declaring the topology done.

---

<a id="inmemory-design"></a>
## 6. Database In-Memory enablement design (L3 design) — TIER 3 (design gate)

**Anchor:** `#inmemory-design` · **task-id:** `inmemory-design`

### When it applies
Decide **what to put In-Memory and how big the pool must be** before sizing it
(`#inmemory-pool`) and flagging objects (`scripts/inmemory_object.sh enable`, T2). Design
gate — recorded against a change ticket, no DDL.

### Decision framework
1. **Candidate selection** — IM helps **analytic / scan-heavy** access on large tables, not
   OLTP point lookups. Pick tables/partitions with: large scans, aggregations, joins on
   them; *low* update rate (IM has a repopulation cost on DML). Use
   `V$IM_SEGMENTS`/AWR + the In-Memory Advisor to rank candidates.
2. **Compression level per object** — trade scan speed vs footprint:
   | Goal | MEMCOMPRESS FOR |
   |------|-----------------|
   | Max query speed (most RAM) | `DML` or `QUERY LOW` |
   | Balanced (default) | `QUERY` / `QUERY HIGH` |
   | Fit more data (least RAM) | `CAPACITY LOW` / `CAPACITY HIGH` |
3. **Population priority** — `PRIORITY NONE|LOW|MEDIUM|HIGH|CRITICAL` controls population
   order after startup; `CRITICAL` populates first. Hot fact tables → higher priority.
4. **Pool size model** — sum each candidate's expected in-memory size (segment size ×
   compression factor; estimate with `DBMS_COMPRESSION` IM advisor or a pilot
   `V$IM_SEGMENTS.inmemory_size`). Add ~20% headroom + space for journals. That sum is the
   `INMEMORY_SIZE` input to `#inmemory-pool`.
5. **Data Guard** — on **Active Data Guard** you can populate the IM store on the **standby**
   (offload analytics) with `INMEMORY` + `inmemory_size` set on the standby; decide whether
   the working set differs from the primary.
6. **Automatic In-Memory (AIM)** — 19c+/23ai can auto-manage population by usage
   (`INMEMORY_AUTOMATIC_LEVEL`); decide manual curation vs AIM.

### Output / deliverable
- [ ] Recorded list: objects → compression level → priority; computed `INMEMORY_SIZE`;
      DG/standby decision; manual vs AIM. Hand the size to `#inmemory-pool`.
- [ ] `log_event advanced-features inmemory-design T3 false ok inmemory_size_target=<n> ...`.

### Rollback / abort guidance
- Design only. Implementation rollback lives in `#inmemory-pool` (pool) and the T2
  `inmemory_object.sh disable` (per-object). A wrong choice is reversible: clear the
  attribute / shrink the pool.

---

## Cross-references & escalation

- **Self-executing T1/T2 work** — compression inventory, OLTP compress enable/disable, HCC
  *attribute* set, In-Memory *object* enable/disable, partition *add/drop* on an
  already-partitioned table, Result Cache *configure*, sharding *inspection* — lives in this
  skill's `scripts/` and `sql/` (T1 immediate; T2 with `--dry-run` default + `--execute`).
- **Exadata storage** (HCC depends on it; IORM, flash cache) belongs to the **Exadata
  skill** — cross-reference it for storage-cell tuning; this skill only sets the HCC
  attribute and rewrites segments.
- **Backup before structural change** — always confirm via the **backup-and-recovery**
  skill; restore/recovery after a bad conversion is that skill's T3 runbooks.
- **Version deltas (19c vs 23ai)** noted inline are consolidated in
  `references/version-notes.md`.
- **Every** procedure above is gated by `require_approval_token` and is **runbook-only**.
  If an agent is ever asked to "just convert/move/deploy it," the correct response is to
  print the relevant section, log `outcome=blocked code=6`, and wait for a human with a token.
