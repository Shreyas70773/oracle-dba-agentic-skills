# Space & Storage Management — Tier-3 runbooks (PRINT-only)

These are **Tier-3** operations: destructive / structural / capacity-with-data-loss-risk.
They **never self-execute**. Every wrapper that lands here has already called
`require_approval_token` / `Require-ApprovalToken` and printed this pointer. A human
operator runs the exact commands below **after** the pre-flight checklist, with a real
change ticket (`--token <CHG...>` or `ODB_APPROVAL_TOKEN=<CHG...>`).

Conventions used throughout:
- **SYSDBA / SYSASM is a T3 exception path** (conventions.md §8): supplied interactively
  by the operator inside the runbook only — never the default, never automatic.
- All commands are stable across **Oracle 19c and 23ai EE** unless a per-version note
  says otherwise. See `references/version-notes.md`.
- Always take/confirm a **backup or restore point** before any structural change, and
  capture the current state so you can **roll back**.
- Replace `<...>` placeholders with real values. Run read-only diagnostics first.

> Quick reference for SYSDBA session via the wallet (no plaintext password):
> ```
> sql /nolog
> SQL> connect /@dba_ai_conn as sysdba      -- wallet-backed; or operator's own SYSDBA login
> ```
> ASM operations use `sqlplus "/ as sysasm"` (OS auth) on the GI/ASM host.

---

## datafile-segment-shrink

**What / why:** Reclaim space by shrinking a segment (table/LOB/index) and/or resizing a
datafile **below** its current allocation. Destructive-adjacent: shrinking moves rows
(rowids change), can briefly lock, and a datafile RESIZE-down fails or corrupts intent if
blocks above the target are in use. T3 — runbook only.

### Pre-flight checklist
- [ ] Change ticket approved; maintenance window if the table is hot (SHRINK SPACE phase can lock briefly).
- [ ] **Backup confirmed current** (RMAN `LIST BACKUP SUMMARY;` shows a recent good backup) OR a guaranteed restore point exists.
- [ ] Row movement implications understood (rowid-dependent app logic, materialized views on rowid, triggers).
- [ ] Segment Advisor reviewed (below) to confirm the space is actually reclaimable.
- [ ] For LOB/partitioned/IOT/domain-index tables: read `version-notes.md` §1–2 — some are NOT online; plan accordingly.
- [ ] No active long-running query/transaction against the segment during the SHRINK phase.

### Diagnostics (read-only — run first)
```sql
-- Reclaimable space recommendation from Segment Advisor:
SELECT o.attr2 AS segment, f.message, f.more_info
FROM   dba_advisor_findings f
JOIN   dba_advisor_objects  o ON o.task_id = f.task_id AND o.object_id = f.object_id
WHERE  f.task_name LIKE 'SYS_AUTO_SPCADV%' OR f.task_name = '<your_task>';

-- Ad-hoc advisor run for one segment:
SELECT * FROM TABLE(DBMS_SPACE.ASA_RECOMMENDATIONS('TRUE','TRUE','FALSE'));

-- High-water-mark / free blocks for a segment:
SET SERVEROUTPUT ON
DECLARE
  v_unfm1 NUMBER; v_unfm2 NUMBER; v_fs1 NUMBER; v_fs2 NUMBER;
  v_fs3 NUMBER; v_fs4 NUMBER; v_full NUMBER;
BEGIN
  DBMS_SPACE.SPACE_USAGE('<OWNER>','<SEGMENT>','TABLE',
     v_unfm1,v_unfm2,v_fs1,v_fs2,v_fs3,v_fs4,v_full);
  DBMS_OUTPUT.PUT_LINE('full blocks='||v_full);
END;
/

-- Datafile headroom (can it shrink, and to what floor?):
SELECT file_id, file_name, bytes/1048576 AS cur_mb, user_bytes/1048576 AS used_mb,
       maxbytes/1048576 AS max_mb, autoextensible
FROM   dba_data_files WHERE tablespace_name = UPPER('<TS>') ORDER BY file_id;
```

### Exact commands (operator)
```sql
-- 1) Segment shrink (online; requires row movement). Two-phase: COMPACT then release HWM.
ALTER TABLE "<OWNER>"."<TABLE>" ENABLE ROW MOVEMENT;
ALTER TABLE "<OWNER>"."<TABLE>" SHRINK SPACE COMPACT;        -- phase 1: relocate rows, no HWM change, low lock
ALTER TABLE "<OWNER>"."<TABLE>" SHRINK SPACE;                -- phase 2: lower HWM (brief lock)
ALTER TABLE "<OWNER>"."<TABLE>" SHRINK SPACE CASCADE;        -- (optional) also shrink dependent indexes/LOBs
-- LOB segment specifically:
ALTER TABLE "<OWNER>"."<TABLE>" MODIFY LOB ("<LOBCOL>") (SHRINK SPACE);

-- 2) THEN resize the datafile down to just above the new HWM (fails ORA-03297 if still in use):
ALTER DATABASE DATAFILE '<file_name_or_id>' RESIZE <newsize>G;   -- e.g. 30G
```
23ai/19c: identical syntax. If `ALTER TABLE ... SHRINK` is not permitted (function-based
index, BasicFile LOB on 19c, IOT overflow), use `DBMS_REDEFINITION` online redefinition
into a fresh, compact table instead (see version-notes.md §1).

### Verification
```sql
SELECT bytes/1048576 AS mb, user_bytes/1048576 AS used_mb
FROM   dba_data_files WHERE file_id = <id>;
SELECT blocks, empty_blocks, num_rows FROM dba_tables WHERE owner='<OWNER>' AND table_name='<TABLE>';
SELECT status FROM dba_indexes WHERE table_owner='<OWNER>' AND table_name='<TABLE>'; -- all VALID
```

### Rollback / back-out
- Shrink/MOVE is **not** auto-reversible at the space level, but **no data is lost** — the
  rows remain. If the app breaks on changed rowids, the fix is forward (recompute), not undo.
- If a SHRINK or RESIZE caused corruption/error: restore the datafile/tablespace from the
  backup confirmed in pre-flight (`RMAN> RESTORE DATAFILE <id>; RECOVER DATAFILE <id>;`).
- A datafile RESIZE-down can be reversed by RESIZE-up (no data risk growing):
  `ALTER DATABASE DATAFILE '<file>' RESIZE <oldsize>G;`
- `ALTER TABLE ... DISABLE ROW MOVEMENT;` to restore the prior table attribute if it was off.

---

## storage-tiering-ilm

**What / why:** Design and apply Information Lifecycle Management (ILM) / Automatic Data
Optimization (ADO) policies — compress cold data, tier segments to cheaper storage based on
Heat Map activity. **Automation -> No**: licensing-sensitive (Advanced Compression option)
and judgement-heavy. T3 — runbook only.

### Pre-flight checklist
- [ ] **Advanced Compression option licensed** on this database (required for Heat Map + ADO on 19c AND 23ai).
- [ ] Change ticket approved; tiering moves data — confirm target tablespace/storage exists and has capacity.
- [ ] Heat Map enabled long enough to have representative access history (weeks, not hours).
- [ ] Backup current; policy execution can rewrite large segments (compression / move).
- [ ] Agreed cold-data thresholds (days since modification / access) with the data owner.

### Diagnostics (read-only — run first)
```sql
SHOW PARAMETER heat_map;                              -- expect ON for ADO automatic tiering
SELECT * FROM v$heat_map_segment WHERE owner='<OWNER>';
SELECT object_name, track_time, segment_write, segment_read, full_scan
FROM   dba_heat_map_seg_histogram WHERE owner='<OWNER>' ORDER BY track_time;
SELECT policy_name, action_type, scope, compression_level, tier_tablespace, enabled
FROM   dba_ilmpolicies;
SELECT * FROM dba_ilmdatamovementpolicies;
SELECT * FROM dba_ilmevaluationdetails;               -- why a policy did/didn't fire
```

### Exact commands (operator)
```sql
-- 1) Enable Heat Map (instance-wide; persists):
ALTER SYSTEM SET HEAT_MAP = ON SCOPE=BOTH;

-- 2a) ADO compression policy (compress segment when no modification for 30 days):
ALTER TABLE "<OWNER>"."<TABLE>" ILM ADD POLICY
  ROW STORE COMPRESS ADVANCED SEGMENT AFTER 30 DAYS OF NO MODIFICATION;

-- 2b) ADO storage-tiering policy (move to a cheaper tablespace when its TS gets full):
ALTER TABLE "<OWNER>"."<TABLE>" ILM ADD POLICY
  TIER TO "<COLD_TS>";                                -- optional: ... READ ONLY / ... SEGMENT
-- or time-based tiering:
ALTER TABLE "<OWNER>"."<TABLE>" ILM ADD POLICY
  TIER TO "<COLD_TS>" SEGMENT AFTER 90 DAYS OF NO ACCESS;

-- 3) Force evaluation / execution rather than waiting for the maintenance window:
DECLARE v_task NUMBER;
BEGIN
  DBMS_ILM.EXECUTE_ILM(owner=>'<OWNER>', object_name=>'<TABLE>',
                       execution_mode=>DBMS_ILM.ILM_EXECUTION_OFFLINE, task_id=>v_task);
  DBMS_OUTPUT.PUT_LINE('ILM task='||v_task);
END;
/

-- (Optional) tune ADO thresholds:
EXEC DBMS_ILM_ADMIN.CUSTOMIZE_ILM(DBMS_ILM_ADMIN.TBS_PERCENT_USED, 85);
EXEC DBMS_ILM_ADMIN.CUSTOMIZE_ILM(DBMS_ILM_ADMIN.TBS_PERCENT_FREE, 25);
```
23ai adds extended policy actions; if a clause errors on 19c, drop to the basic
`ROW STORE COMPRESS ADVANCED` / `TIER TO` forms above (version-notes.md §3).

### Verification
```sql
SELECT policy_name, enabled FROM dba_ilmobjects WHERE object_name='<TABLE>';
SELECT task_id, state, completion_time FROM dba_ilmtasks ORDER BY task_id DESC;
SELECT compression FROM dba_tables WHERE owner='<OWNER>' AND table_name='<TABLE>';
SELECT tablespace_name FROM dba_tables WHERE owner='<OWNER>' AND table_name='<TABLE>'; -- moved?
```

### Rollback / back-out
```sql
ALTER TABLE "<OWNER>"."<TABLE>" ILM DELETE POLICY <policy_name>;   -- remove a policy
ALTER TABLE "<OWNER>"."<TABLE>" ILM DELETE_ALL;                    -- remove all policies on the table
-- Undo a compression/move by moving back uncompressed:
ALTER TABLE "<OWNER>"."<TABLE>" MOVE TABLESPACE "<ORIG_TS>" NOCOMPRESS ONLINE UPDATE INDEXES;
ALTER SYSTEM SET HEAT_MAP = OFF SCOPE=BOTH;                        -- if disabling the feature
```

---

## asm-disk-drop

**What / why:** `ALTER DISKGROUP ... DROP DISK` migrates the dropped disk's contents onto
remaining disks via rebalance and can **reduce redundancy / usable space** until rebalance
completes. Structural. T3 — runbook only. Host op via **SYSASM** (OS auth), not `connect_db`
(see version-notes.md §7 for why the ASM path bypasses the SQLcl helper).

### Pre-flight checklist
- [ ] Change ticket approved; rebalance can run for hours and adds I/O load — pick a window.
- [ ] Confirm redundancy survives the drop (NORMAL needs >=2 failgroups, HIGH needs >=3 *after* the drop).
- [ ] Confirm free space on remaining disks >= the dropped disk's used space.
- [ ] No other rebalance already running on the diskgroup.
- [ ] You are on the GI/ASM host as the grid owner; `sqlplus "/ as sysasm"` works.

### Diagnostics (read-only — run first, as SYSASM)
```sql
-- sqlplus "/ as sysasm"
SELECT name, state, type, total_mb, free_mb, required_mirror_free_mb, usable_file_mb
FROM   v$asm_diskgroup WHERE name = UPPER('<DG>');
SELECT d.name, d.path, d.mount_status, d.mode_status, d.state,
       d.total_mb, d.free_mb, d.failgroup
FROM   v$asm_disk d JOIN v$asm_diskgroup g ON g.group_number=d.group_number
WHERE  g.name = UPPER('<DG>') ORDER BY d.failgroup, d.name;
SELECT * FROM v$asm_operation WHERE group_number =
  (SELECT group_number FROM v$asm_diskgroup WHERE name=UPPER('<DG>'));   -- expect no rows
```

### Exact commands (operator, as SYSASM)
```sql
-- sqlplus "/ as sysasm"
-- 1) Drop the disk(s) and let ASM rebalance the data off them:
ALTER DISKGROUP <DG> DROP DISK <DISK_NAME> [, <DISK_NAME2> ...] REBALANCE POWER 4;

-- 2) Wait for rebalance to FINISH before reusing/removing the LUN.
--    Poll until v$asm_operation returns no rows for the diskgroup:
SELECT operation, state, power, sofar, est_work, est_minutes
FROM   v$asm_operation WHERE group_number =
  (SELECT group_number FROM v$asm_diskgroup WHERE name=UPPER('<DG>'));

-- 3) Only AFTER the disk shows HDR=FORMER / no longer a member, release it at the OS/storage layer.
```

### Verification
```sql
SELECT name, header_status, mode_status FROM v$asm_disk WHERE path = '<dropped_path>';  -- FORMER/CANDIDATE
SELECT name, total_mb, free_mb, usable_file_mb FROM v$asm_diskgroup WHERE name=UPPER('<DG>');
SELECT count(*) FROM v$asm_operation WHERE group_number =
  (SELECT group_number FROM v$asm_diskgroup WHERE name=UPPER('<DG>'));   -- 0 = rebalance done
```

### Rollback / back-out
- **Before rebalance completes** you can cancel the drop by undropping:
  `ALTER DISKGROUP <DG> UNDROP DISKS;` (only valid while the DROP is still pending/rebalancing).
- After completion, re-add the disk to restore capacity:
  `ALTER DISKGROUP <DG> ADD DISK '<path>' REBALANCE POWER 4;`
- Halt an in-flight rebalance if it is hurting production:
  `ALTER DISKGROUP <DG> REBALANCE POWER 0;` then resume later with a power 1..1024.

---

## drop-datafile

**What / why:** `ALTER TABLESPACE ... DROP DATAFILE` (or DROP TABLESPACE ... INCLUDING
CONTENTS AND DATAFILES) permanently removes a datafile. Destructive/structural. T3 — runbook
only. Safe **only** when the datafile contains no used extents (e.g. a just-added file).

### Pre-flight checklist
- [ ] Change ticket approved; backup confirmed current.
- [ ] Target datafile has **zero used extents** (DROP DATAFILE only works on an empty file).
- [ ] You know the exact file_id / file_name (no ambiguity).
- [ ] If the file has data, you must first MOVE/relocate its segments out (a separate planned task).

### Diagnostics (read-only — run first)
```sql
SELECT file_id, file_name, tablespace_name, bytes/1048576 AS mb, autoextensible
FROM   dba_data_files WHERE file_id = <id>;
-- Used extents in this specific file (must be 0 to DROP DATAFILE):
SELECT NVL(SUM(bytes),0)/1048576 AS used_mb
FROM   dba_extents WHERE file_id = <id>;
SELECT COUNT(*) FROM dba_data_files WHERE tablespace_name = UPPER('<TS>'); -- not the last/only file
```

### Exact commands (operator)
```sql
-- Empty datafile (no used extents) — clean drop:
ALTER TABLESPACE "<TS>" DROP DATAFILE '<file_name>';     -- or DROP DATAFILE <file_id>;
```
19c/23ai: identical. `ALTER TABLESPACE DROP DATAFILE` errors (ORA-03262) if the file is not
empty — that is the built-in safety; do **not** force it.

### Verification
```sql
SELECT COUNT(*) FROM dba_data_files WHERE file_name = '<file_name>';  -- expect 0
SELECT status FROM dba_tablespaces WHERE tablespace_name = UPPER('<TS>'); -- ONLINE
```

### Rollback / back-out
- A dropped **empty** datafile carried no data, so there is nothing to recover; simply
  re-add it if it was a mistake: `ALTER TABLESPACE "<TS>" ADD DATAFILE '<file>' SIZE <n>G ...;`
  (or use `scripts/add_datafile.sh|.ps1`).
- If the wrong (non-empty) file was somehow removed: restore from the pre-flight backup
  (`RMAN> RESTORE DATAFILE <id>; RECOVER DATAFILE <id>;`).

---

## drop-tempfile

**What / why:** `ALTER DATABASE TEMPFILE ... DROP INCLUDING DATAFILES` removes a tempfile.
Structural. T3 — runbook only. Temp data is transient (no recovery of contents needed), but a
tempfile in active use must be quiesced first or sessions error with ORA-25153.

### Pre-flight checklist
- [ ] Change ticket approved.
- [ ] Not the last tempfile of the **default** temporary tablespace (or set a different default first).
- [ ] Low temp activity / window — active sorts using the file will be disrupted.
- [ ] Exact tempfile file_id / file_name confirmed.

### Diagnostics (read-only — run first)
```sql
SELECT file_id, file_name, tablespace_name, bytes/1048576 AS mb, autoextensible
FROM   dba_temp_files ORDER BY tablespace_name, file_id;
SELECT property_value AS default_temp_ts FROM database_properties
WHERE  property_name = 'DEFAULT_TEMP_TABLESPACE';
-- Current temp usage (who is using temp right now):
SELECT s.sid, s.username, u.tablespace, u.blocks
FROM   v$tempseg_usage u JOIN v$session s ON s.saddr = u.session_addr;
```

### Exact commands (operator)
```sql
-- Optionally move the default elsewhere first if dropping from the default temp TS:
ALTER DATABASE DEFAULT TEMPORARY TABLESPACE "<OTHER_TEMP_TS>";
-- Drop the tempfile and remove the OS/ASM file:
ALTER DATABASE TEMPFILE '<file_name>' DROP INCLUDING DATAFILES;   -- or TEMPFILE <file_id>
```
19c/23ai: identical.

### Verification
```sql
SELECT COUNT(*) FROM dba_temp_files WHERE file_name = '<file_name>';  -- expect 0
SELECT COUNT(*) FROM dba_temp_files WHERE tablespace_name = UPPER('<TEMP_TS>'); -- >=1 remains if TS kept
```

### Rollback / back-out
- Temp content is not recoverable and not needed; re-add a tempfile to restore capacity:
  `ALTER TABLESPACE "<TEMP_TS>" ADD TEMPFILE '<file>' SIZE <n>G AUTOEXTEND ON NEXT 256M MAXSIZE <m>G;`
  (or use `scripts/temp_manage.sh|.ps1 --op addfile`).
- If you changed the default temp tablespace and need to revert:
  `ALTER DATABASE DEFAULT TEMPORARY TABLESPACE "<ORIGINAL_TEMP_TS>";`

---

## undo-tablespace-switch

**What / why:** Replace the active undo tablespace: create a new (larger) undo TS, switch
`undo_tablespace`, then drop the old one once no active/unexpired undo remains. Structural +
instance-wide parameter change + DROP. T3 — runbook only. (Tuning retention/guarantee and
growing the existing undo file is the T2 path: `scripts/undo_retention.sh|.ps1`.)

### Pre-flight checklist
- [ ] Change ticket approved; backup/SPFILE backup confirmed (`CREATE PFILE='...' FROM SPFILE;`).
- [ ] New undo TS sized >= current undo TS + headroom for `undo_retention` * peak undo rate.
- [ ] RAC: each instance has its own `undo_tablespace`; repeat per instance (`SID='<inst>'`).
- [ ] Plan to wait out `undo_retention` (+ any GUARANTEE) before dropping the OLD undo TS, so no
      unexpired undo is lost (avoids ORA-30036 / flashback breakage).
- [ ] Record the current value for rollback: `SHOW PARAMETER undo_tablespace;`.

### Diagnostics (read-only — run first)
```sql
SELECT name, value FROM v$parameter WHERE name IN ('undo_management','undo_tablespace','undo_retention');
SELECT tablespace_name, status, SUM(bytes)/1048576 AS mb
FROM   dba_data_files JOIN dba_tablespaces USING (tablespace_name)
WHERE  contents = 'UNDO' GROUP BY tablespace_name, status;
SELECT status, COUNT(*) FROM dba_undo_extents GROUP BY status;  -- ACTIVE/UNEXPIRED must drain before drop
SELECT MAX(tuned_undoretention) FROM v$undostat WHERE begin_time > SYSDATE - 1;
```

### Exact commands (operator)
```sql
-- 1) Create the new undo tablespace (sized for retention):
CREATE UNDO TABLESPACE UNDOTBS_NEW
  DATAFILE '<+DATA or path>' SIZE 20G AUTOEXTEND ON NEXT 512M MAXSIZE 60G;
-- (or use scripts/tablespace_create.sh --type UNDO ... for the create step)

-- 2) Switch the instance to it (persisted):
ALTER SYSTEM SET undo_tablespace = UNDOTBS_NEW SCOPE=BOTH;
--    RAC, per instance:  ALTER SYSTEM SET undo_tablespace=UNDOTBS_NEW SCOPE=BOTH SID='<inst>';

-- 3) WAIT: let the old TS drain. Do not drop until no ACTIVE/UNEXPIRED undo remains
--    (sleep at least undo_retention seconds; longer if RETENTION GUARANTEE):
SELECT status, COUNT(*) FROM dba_undo_extents
WHERE  tablespace_name = 'UNDOTBS_OLD' GROUP BY status;   -- want only EXPIRED

-- 4) Drop the old undo tablespace and its files:
DROP TABLESPACE UNDOTBS_OLD INCLUDING CONTENTS AND DATAFILES;
```

### Verification
```sql
SELECT value FROM v$parameter WHERE name = 'undo_tablespace';       -- = UNDOTBS_NEW
SELECT COUNT(*) FROM dba_tablespaces WHERE tablespace_name = 'UNDOTBS_OLD'; -- expect 0 after drop
SELECT SUM(ssolderrcnt) AS ora01555 FROM v$undostat WHERE begin_time > SYSDATE - 1; -- no new ORA-01555
```

### Rollback / back-out
- **Before the DROP**, switch back instantly (the old TS still exists):
  `ALTER SYSTEM SET undo_tablespace = UNDOTBS_OLD SCOPE=BOTH;`  then drop the NEW one if unwanted.
- Keep both undo tablespaces during a soak period; only DROP the old one after confidence.
- If the SPFILE change misbehaves: restore from the PFILE captured in pre-flight
  (`CREATE SPFILE FROM PFILE='...';` then restart) — never edit the SPFILE binary directly.
- After an erroneous DROP: restore the dropped undo TS datafiles from the pre-flight backup
  and recover, or recreate a new undo TS and switch to it.
