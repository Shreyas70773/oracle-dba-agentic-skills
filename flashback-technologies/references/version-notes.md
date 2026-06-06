# Flashback Technologies - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the flashback-technologies skill — Flashback Query /
Version Query, Flashback Table, Flashback Drop (recyclebin), Flashback Transaction
(TRANSACTION_BACKOUT), restore points (normal / guaranteed), Flashback Data Archive (FDA),
and the Tier-3 FLASHBACK DATABASE rewind. All SQL / PL-SQL in this skill is written to run on
BOTH releases; where behaviour differs the wrapper either branches or the operator follows the
per-version note here. Per `_common/references/conventions.md` section 11, record any new
per-version branch in this file.

## At-a-glance summary

- **Flashback SQL/DDL is version-neutral.** Every `FLASHBACK TABLE`, `FLASHBACK ... TO BEFORE
  DROP`, `AS OF` / `VERSIONS BETWEEN`, `DBMS_FLASHBACK.TRANSACTION_BACKOUT`,
  `CREATE/DROP RESTORE POINT`, `CREATE/ALTER FLASHBACK ARCHIVE`, and `FLASHBACK DATABASE`
  construct runs unchanged on 19c and 23ai. No version branching is needed in the scripts.
- **All `V$` / `DBA_*` views used here exist on both** (`V$RESTORE_POINT`,
  `V$FLASHBACK_DATABASE_LOG`, `V$DATABASE`, `DBA_RECYCLEBIN`, `DBA_TABLES`,
  `DBA_FLASHBACK_ARCHIVE[_TS|_TABLES]`, `FLASHBACK_TRANSACTION_QUERY`,
  `DBA_FLASHBACK_TXN_STATE`, `V$RECOVERY_AREA_USAGE`) with the same columns.
- **A guaranteed restore point needs ARCHIVELOG + FRA but NOT FLASHBACK DATABASE ON** — true
  on both releases. Dropping a guaranteed RP frees pinned flashback space irreversibly on both.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; it operates against
  whatever container `dba_ai_conn` selects. PDB-scoped flashback differs from whole-CDB scope.
- **Minimal + PK supplemental logging is the prerequisite for Transaction Backout** on both
  releases; identical `ALTER DATABASE ADD SUPPLEMENTAL LOG DATA ...` syntax.

(Detailed per-family tables follow.)

## Flashback Query / Version Query (read-only, T1)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `SELECT ... AS OF {SCN\|TIMESTAMP}` | Supported | Supported | Same `flashback_query.sql`; operator supplies the AS OF expression verbatim. |
| `... VERSIONS BETWEEN {SCN\|TIMESTAMP} a AND b` + pseudo-columns (`VERSIONS_STARTSCN`, `VERSIONS_ENDSCN`, `VERSIONS_OPERATION`, `VERSIONS_XID`) | Supported | Supported | Same query; `VERSIONS_XID` feeds Flashback Transaction. |
| Dependence on UNDO retention | Bounded by `undo_retention` / undo tablespace size | Same model | Beyond undo -> ORA-01555/ORA-08180; use FDA-backed history or backup recovery. |
| `TIMESTAMP_TO_SCN` / `SCN_TO_TIMESTAMP` | Supported | Supported | Used for time<->SCN mapping. |
| `FETCH FIRST n ROWS ONLY` row-limit | Supported (12c+) | Supported | Used in the query SQL; no `ROWNUM` fallback needed. |

## Flashback Table & Flashback Drop (T2)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `FLASHBACK TABLE ... TO {SCN\|TIMESTAMP\|RESTORE POINT}` | Supported | Supported | Same `flashback_table.sql`; requires row movement (enabled idempotently). |
| Row movement requirement (`ALTER TABLE ... ENABLE ROW MOVEMENT`) | Required | Required | SQL enables it if missing and reports newly-enabled vs already-on. |
| `FLASHBACK TABLE ... TO BEFORE DROP [RENAME TO]` (recyclebin) | Supported | Supported | Same `flashback_drop.sql`. |
| `recyclebin` parameter default ON | ON | ON | `recyclebin_list.sql` reports it; OFF means dropped tables are gone. |
| `DBA_RECYCLEBIN` columns (`OWNER`, `ORIGINAL_NAME`, `OBJECT_NAME`, `TYPE`, `DROPTIME`, `CAN_UNDROP`) | Present | Present | Same list query/idempotency probe. |
| Indexes/constraints return with `BIN$` names after undrop | True | True | Documented in the SQL; rename afterward if standards require. |

## Flashback Transaction (T1 report / T2 backout)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `FLASHBACK_TRANSACTION_QUERY` view (`OPERATION`, `TABLE_NAME`, `UNDO_SQL`, `UNDO_CHANGE#`, `XID`) | Present | Present | Same `flashback_transaction_report.sql` preview. |
| `DBMS_FLASHBACK.TRANSACTION_BACKOUT` + option constants (`NOCASCADE`, `CASCADE`, `NOCASCADE_FORCE`, `NONCONFLICT_ONLY`) | Supported | Supported | Same constant mapping in `flashback_transaction_backout.sql`. |
| Prerequisite: minimal (+ PK) supplemental logging | Required | Required | Precheck enforces MIN; enabling it is the T3 `#supplemental-logging` runbook. |
| Privileges: `FLASHBACK`, `SELECT ANY TRANSACTION`, `EXECUTE ON DBMS_FLASHBACK` | Required | Required | Granted to `dba_ai_conn` out of band; same on both. |
| `DBA_FLASHBACK_TXN_STATE` / `DBA_FLASHBACK_TXN_REPORT` (backout audit) | Present | Present | Postcheck reads `DBA_FLASHBACK_TXN_STATE` for the XID. |
| "nothing to back out" condition (ORA-55504 / ORA-55505) | Same codes | Same codes | Mapped to NOOP for idempotency on both. |

## Restore points (T1 list / T2 create+drop)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE RESTORE POINT name [GUARANTEE FLASHBACK DATABASE]` | Supported | Supported | Same `restore_point_create.sql` (normal or `--guarantee`). |
| `DROP RESTORE POINT name` | Supported | Supported | Same `restore_point_drop.sql`; gated by `--confirm-drop`. |
| `V$RESTORE_POINT` columns (`NAME`, `SCN`, `GUARANTEE_FLASHBACK_DATABASE`, `STORAGE_SIZE`, `TIME`) | Present | Present | Same list/postcheck queries. |
| Guaranteed RP preconditions: ARCHIVELOG + configured FRA; FLASHBACK DATABASE need NOT be ON | True | True | Precheck verifies ARCHIVELOG + FRA only when `--guarantee`. |
| PDB-local vs CDB restore points | PDB & CDB RPs exist in multitenant | 23ai CDB-only; PDB/CDB RP behaviour as in 19c+ | Wrapper creates the RP against the connected container; PDB scope decisions are documented in the runbook. |
| Dropping a guaranteed RP frees pinned flashback space (irreversible window loss) | True | True | Loud warning + `--confirm-drop` on both. |

## Flashback Data Archive (FDA / "Total Recall")

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `CREATE/ALTER FLASHBACK ARCHIVE ... TABLESPACE ... [QUOTA n M] RETENTION n DAY [DEFAULT]` | Supported | Supported | Same `fda_setup.sql`; idempotent create-or-alter-retention. |
| FDA is included with EE (no separate Advanced Compression license needed for base FDA) | EE feature | EE feature | No licensing branch; optional FDA history-table compression (HCC/ACO) is separate and not enabled here. |
| `ALTER TABLE ... FLASHBACK ARCHIVE [name]` / `NO FLASHBACK ARCHIVE` | Supported | Supported | Enable is idempotent (skip if already archived into the same archive). |
| `DBA_FLASHBACK_ARCHIVE`, `DBA_FLASHBACK_ARCHIVE_TS`, `DBA_FLASHBACK_ARCHIVE_TABLES` (+ `RETENTION_IN_DAYS`, `STATUS`) | Present | Present | Same status/postcheck queries. |
| Query archived history with `AS OF` beyond undo retention | Supported on FDA-enabled tables | Supported | Flashback Query transparently reads FDA history when the table is archive-enabled. |
| User-context / optimization improvements | Baseline | Incremental 23ai improvements (transparent) | Behaviourally transparent to the wrapper; no branch. |

## FLASHBACK DATABASE & flashback enablement (Tier-3 runbooks)

Scope: deltas the operator should know when following `references/runbooks.md`
(`#flashback-database`, `#enable-flashback`, `#supplemental-logging`). Plan-only / human-driven;
deltas are flagged inline in the runbook and consolidated here.

| Aspect | 19c | 23ai | Note for the runbook |
|--------|-----|------|----------------------|
| `FLASHBACK DATABASE TO {RESTORE POINT\|SCN\|TIMESTAMP}` (whole CDB, DB MOUNTed) + `OPEN RESETLOGS` | Supported | Supported | Same syntax/state machine; rewinds whole DB, new incarnation. |
| `FLASHBACK PLUGGABLE DATABASE <pdb> TO ...` (PDB closed) + `OPEN RESETLOGS` | Supported (multitenant) | Supported (CDB-only) | 23ai is CDB-only; per-PDB flashback is more self-contained (per-PDB flashback logs). Scope to the connected container. |
| `ALTER DATABASE OPEN READ ONLY` to preview before committing | Supported | Supported | Lets the operator verify the target before `OPEN RESETLOGS`. |
| Enabling FLASHBACK DATABASE while OPEN (online) | **Requires MOUNT** | **Online enable supported** (`ALTER DATABASE FLASHBACK ON` with DB OPEN) | `#enable-flashback` branches on release: 19c shut/MOUNT/ON/OPEN; 23ai online ON. Verify on patch level. |
| `db_flashback_retention_target`, `V$FLASHBACK_DATABASE_LOG` (`OLDEST_FLASHBACK_SCN/TIME`, `RETENTION_TARGET`, `FLASHBACK_SIZE`) | Present | Present | Same window/size checks; no branch. |
| Flashback window vs target | Bounded by flashback logs + FRA | Same model | If `OLDEST_FLASHBACK_*` is newer than the target, escalate to PITR/restore (backup-and-recovery skill). |
| `FLASHBACK_ON` values (`YES` / `NO` / `RESTORE POINT ONLY`) | Present | Present | Capability check identical. |
| Per-PDB `ALTER PLUGGABLE DATABASE <pdb> FLASHBACK ON` | Where supported | Improved per-PDB handling | Confirm support on release; record observed behaviour. |
| `ALTER DATABASE ADD/DROP SUPPLEMENTAL LOG DATA [(PRIMARY KEY) COLUMNS]` | Supported | Supported | Identical; DB-wide, no restart. |

FLASHBACK DATABASE is the fast in-window alternative to whole-DB **PITR**: when a guaranteed
restore point was pinned beforehand (or flashback DB is ON and the window covers the target),
it rewinds in seconds-to-minutes instead of a full restore. When the window does not reach the
target, the backup-and-recovery skill's `#pitr` / `#media-recover` runbooks take over.

## Deprecations / desupport relevant to flashback (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** No script assumes non-CDB; all work targets
  the container `dba_ai_conn` selects. PDB vs CDB flashback scope is an operator decision in
  the runbook.
- No deprecated `V$` / `DBA_*` / `ALL_*` views or removed parameters from the 19c->23ai jump
  are used by this skill; every queried object is present and identical on both.
- Legacy `exp`/`imp` are not used anywhere here (FDA history and flashback are in-DB features).

## General

- All `V$` / `DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here are present
  and behave identically on both releases.
- The only material per-version branch is **online enable of FLASHBACK DATABASE** (23ai) vs
  **MOUNT-required enable** (19c), handled in runbook `#enable-flashback`.
- Any future per-version branch should be added to the relevant wrapper/runbook and noted here,
  per `_common/references/conventions.md` section 11.
