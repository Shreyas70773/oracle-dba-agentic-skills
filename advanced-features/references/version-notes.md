# Advanced Features - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the Advanced Features skill — Basic/OLTP/Advanced Row
compression, Hybrid Columnar Compression (HCC), Database In-Memory, Partitioning, Oracle
Sharding, and server Result Cache. All SQL / DDL / GDSCTL commands in this skill are
written to run on BOTH releases; where behaviour differs the wrapper branches, the SQL
guards defensively, or the operator follows the per-version note below. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; in-DB work targets
  whatever container `dba_ai_conn` selects. Parameter scope (CDB root vs PDB) matters for
  In-Memory and Result Cache — `ALTER SYSTEM` in the wrong container is a classic mistake.
- **All `V$`/`GV$`/`DBA_*` views and parameters this skill queries exist on both releases**:
  `DBA_TABLES.COMPRESSION/COMPRESS_FOR/INMEMORY/INMEMORY_PRIORITY/INMEMORY_COMPRESSION`,
  `DBA_TAB_PARTITIONS`, `DBA_PART_TABLES`, `DBA_PART_INDEXES`, `DBA_IND_PARTITIONS`,
  `DBA_SEGMENTS`, `V$PARAMETER`, `V$INMEMORY_AREA`, `V$IM_SEGMENTS`, `V$CELL`,
  `V$RESULT_CACHE_STATISTICS`, `DBMS_RESULT_CACHE`. `FETCH FIRST n ROWS ONLY` is used and is
  supported on both (12c+).
- **Compression and partitioning DDL syntax is identical on 19c and 23ai** for everything
  this skill issues (`ROW STORE COMPRESS ADVANCED`, `COLUMN STORE COMPRESS FOR ...`,
  `MOVE ONLINE`, `ADD/DROP PARTITION ... UPDATE INDEXES`, `MODIFY ... PARTITION BY ... ONLINE`).
  The deltas are in defaults, dynamic-vs-static behaviour, and new 23ai options — below.

## Basic / OLTP / Advanced Row compression (Advanced Compression Option)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ALTER TABLE ... ROW STORE COMPRESS ADVANCED` (a.k.a. OLTP compression) | Supported | Supported | `sql/oltp_compress_enable.sql`; identical DDL, no branch. |
| `DBA_TABLES.COMPRESS_FOR` value for Advanced Row | `ADVANCED` (legacy `OLTP` on upgraded 11g objects) | `ADVANCED` | Idempotency guard treats both `ADVANCED` and `OLTP` as already-compressed. |
| `ALTER TABLE ... MOVE ONLINE` to compress existing rows (indexes stay valid) | 12.2+ supported | Supported | `enable`/`disable` with `--online yes`; identical. |
| Advanced Compression Option licensing | Required | Required | Operator confirms before `enable`; skill never auto-licenses. |
| `NOCOMPRESS` to de-compress (+ `MOVE ONLINE` to rewrite) | Supported | Supported | `sql/oltp_compress_disable.sql`; the reversible rollback path. |

## Hybrid Columnar Compression (HCC)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `COLUMN STORE COMPRESS FOR QUERY LOW|QUERY HIGH|ARCHIVE LOW|ARCHIVE HIGH` attribute | Supported | Supported | `sql/hcc_set_attribute.sql`; identical clause, no branch. |
| Storage qualification (HCC physically compresses only on Exadata/ExaCC/ZFSSA/qualified arrays) | Same rule | Same rule | `sql/hcc_eligibility_report.sql` probes `V$CELL` defensively (degrades to `exadata_cells=0` if absent/inaccessible). |
| `DBA_TABLES.COMPRESS_FOR` stored values | `QUERY LOW`/`QUERY HIGH`/`ARCHIVE LOW`/`ARCHIVE HIGH` | Same | Postcheck matches these strings; wrapper maps `QUERY_HIGH` → `QUERY HIGH`. |
| `MOVE [ONLINE] COLUMN STORE COMPRESS FOR ...` to rewrite existing rows | Supported (`MOVE ONLINE` 12.2+) | Supported | **T3 `#hcc-bulk-move`** only; the T2 wrapper never moves segments. |
| `DBMS_COMPRESSION.GET_COMPRESSION_TYPE` proof per row/block | Present | Present | Used in the runbook verification step. |
| HCC behaviour under DML (updates migrate rows to lower compression) | Same caveat | Same caveat | Runbook insists on cold/low-DML targets via `DBA_TAB_MODIFICATIONS`. |

## Database In-Memory (Database In-Memory option)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Per-object `INMEMORY MEMCOMPRESS FOR ... PRIORITY ...` attribute | Supported | Supported | `sql/inmemory_object.sql`; identical DDL. Fully reversible (`NO INMEMORY`). |
| **`INMEMORY_SIZE` dynamic increase** (no restart, up to `SGA_MAX_SIZE` headroom) | Available via the **dynamic-IM enhancement** (19.x) — confirm on the patch level; classic 19c treats it as **static (restart to change)** | Supported — increase dynamically with `SCOPE=BOTH`; **decrease still needs a restart** | **T3 `#inmemory-pool`** documents BOTH the static restart path (A) and the dynamic-increase path (B); operator confirms which applies on their release. The T2 wrapper never sizes the pool. |
| `MEMORY_TARGET` (AMM) + In-Memory | Incompatible — must run ASMM (`MEMORY_TARGET=0`) | Incompatible — same | Runbook migrates off AMM in the same restart; documented in `#inmemory-pool`. |
| Automatic In-Memory (`INMEMORY_AUTOMATIC_LEVEL` LOW/MEDIUM/HIGH) | Available | Available (HIGH evolves) | `#inmemory-design` weighs manual curation vs AIM. |
| `V$INMEMORY_AREA`, `V$IM_SEGMENTS` (`populate_status`, `inmemory_size`, `inmemory_compression`) | Present | Present | `sql/inmemory_report.sql`; no branch. |
| `DBMS_INMEMORY.POPULATE` to force population | Present | Present | Runbook re-population step. |
| Active Data Guard In-Memory on the standby | Supported (license) | Supported | `#inmemory-design` decides whether the standby working set differs. |
| `inmemory_expressions_usage`, `inmemory_virtual_columns` parameters | Present | Present (defaults may evolve) | Report's parameter IN-list tolerates absentees (a missing param simply does not appear). |

## Partitioning (included in EE)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `ADD/DROP PARTITION [UPDATE INDEXES]` on an already-partitioned table | Supported | Supported | `sql/partition_add.sql` / `partition_drop.sql`; identical. |
| INTERVAL partitioning auto-creates RANGE partitions on insert | Supported | Supported | `add` detects a non-null `DBA_PART_TABLES.INTERVAL` and no-ops. |
| `ALTER TABLE ... MODIFY PARTITION BY ... ONLINE` (heap→partitioned, online) | 12.2+ supported | Supported, with more online-conversion flexibility | **T3 `#partition-convert`** route 3A; both releases accept the forms shown. |
| `DBMS_REDEFINITION` online redefinition (full control) | Supported | Supported | **T3 `#partition-convert`** route 3B; API identical. |
| RANGE/LIST/HASH/INTERVAL/composite/REFERENCE/virtual-column methods | All supported | All supported (23ai adds further automation) | `#partition-strategy` method matrix is release-neutral. |
| Automatic Data Optimization (ADO) ILM policies (`ALTER TABLE ... ILM ADD POLICY`) | Supported (license: Advanced Compression for storage tiering) | Supported | Referenced in `#partition-strategy` step 6; combine with `#hcc-bulk-move`. |
| `DBA_PART_TABLES.PARTITION_COUNT`/`INTERVAL`, `DBA_IND_PARTITIONS.STATUS` (UNUSABLE) | Present | Present | `sql/partition_report.sql`; no branch. |

## Oracle Sharding

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| GDSCTL flow (`create shardcatalog` / `add gsm` / `create shard` / `deploy`) | Supported | Same shape, some `DEPLOY` steps simplified | **T3 `#sharding`** documents the classic Data-Guard-replicated flow that works on both. |
| Shard HA replication | Data Guard / Active Data Guard (or GoldenGate) | **adds RAFT-based native replication** (replication units) as an alternative to Data Guard | Runbook calls out the 23ai RAFT path as an alternative; operator confirms against release docs. |
| `CREATE SHARDED TABLE ... PARTITION BY CONSISTENT HASH ... TABLESPACE SET`, `CREATE DUPLICATED TABLE`, `PARTITION BY REFERENCE` | Supported | Supported | In-DB DDL on the catalog via `dba_ai_conn`; identical. |
| `GSMADMIN_INTERNAL` catalog metadata (`DATABASE`, `CHUNKS`, `SHARDED_TABLES`) | Present on a catalog | Present on a catalog | `sql/sharding_topology_report.sql` probes `DBA_OBJECTS` for these (read-only). |
| Host tooling (`gdsctl`, `gsm`, `srvctl`) cannot go through SQLcl MCP | Same | Same | All setup/management is **T3 host-level**; only inspection runs in-DB. |

## Server Result Cache

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `RESULT_CACHE_MODE` (MANUAL/FORCE), `RESULT_CACHE_MAX_SIZE`, `RESULT_CACHE_MAX_RESULT` — **dynamic** (`ALTER SYSTEM`, no restart) | Dynamic | Dynamic | `sql/result_cache_configure.sql`; only ALTERs differing params (idempotent). Fully reversible. |
| `MAX_SIZE=0` disables the cache | Supported | Supported | `--max-mb 0`; documented disable path. |
| Multitenant scope (PDB vs CDB root) for the parameters | Per-container | Per-container (CDB-only architecture) | `dba_ai_conn` binds the container; operator runs in the intended PDB/CDB. |
| `DBMS_RESULT_CACHE.STATUS` / `.MEMORY_REPORT`, `V$RESULT_CACHE_STATISTICS` | Present | Present | `sql/result_cache_report.sql`; no branch. |

## Deprecations / desupport relevant to Advanced Features (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** All in-DB work targets the container
  `dba_ai_conn` selects; parameter-scope discipline (CDB root vs PDB) is enforced by the
  operator running in the right container.
- No deprecated `V$`/`DBA_*` views or removed parameters from the 19c->23ai jump are used by
  this skill; every query targets objects present in both releases, and the HCC storage
  probe degrades gracefully where `V$CELL` is empty/inaccessible.
- Legacy `OLTP` compression keyword: still accepted; `ROW STORE COMPRESS ADVANCED` is the
  canonical form on both. The idempotency guard recognises both `ADVANCED` and `OLTP`.

## General

- The `.sh` and `.ps1` for each task are behaviour-equivalent; argument parsing differs
  (POSIX `--owner` vs PowerShell `-Owner`) but tier, dry-run default, prechecks, SQL
  invoked, postchecks, idempotency, and exit codes match.
- Every structural / restart-requiring / host-level action is **T3 runbook-only** and gated
  by `require_approval_token`; the T2 wrappers stop at the safe boundary and point to the
  runbook. **When in doubt, runbook.**
- Any future per-version branch should be added to the relevant wrapper or `sql/` file and
  noted here, per `_common/references/conventions.md` section 11.
