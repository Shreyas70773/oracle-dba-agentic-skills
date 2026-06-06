# Performance Tuning & Diagnostics — Tier-3 Runbooks (PRINT-ONLY)

These runbooks cover the **destructive / structural / plan-changing (TIER 3)** actions
in the performance-tuning domain. They are **PRINT-ONLY**: the skill never auto-executes
any command here. A human operator follows the pre-flight checklist, then runs the exact
commands manually under change control.

## How to use these runbooks

- Every action below is gated by `require_approval_token` / `Require-ApprovalToken`.
  Supply a real change ticket via `--token <TICKET>` or `ODB_APPROVAL_TOKEN=<TICKET>`.
  Placeholders (`TODO`, `CHANGE_ME`, `none`, empty) are rejected; the token value is never logged.
- In-DB commands run through the SQLcl saved connection **`dba_ai_conn`** (wallet-backed).
  **Never** put a username/password/connect string on the command line.
- **SYSDBA is an exception path.** A step is marked `[SYSDBA]` only where it is unavoidable
  (e.g. an SPFILE change needing a restart, or a `STARTUP`/`SHUTDOWN`). The operator supplies
  that privileged connection interactively — it is never the default and never auto-run.
- Commands are valid on **Oracle 19c and 23ai, Enterprise Edition**. Where a version differs,
  both forms are shown. See `references/version-notes.md` for the deltas.
- Always capture a **back-out** (restore point / saved stats / saved plan / old parameter value)
  **before** the change.

Anchor index (matches the SKILL.md risk map):
`#sql-tuning-advisor` · `#sql-tuning` · `#baseline-drop` · `#kill-session-escalation` ·
`#index-strategy` · `#wait-event` · `#latch-mutex` · `#memory-tuning` ·
`#optimizer-param-tuning` · `#histogram-skew` · `#parallel-exec-tuning` ·
`#realtime-sqlmon` · `#database-replay` · `#partitioning`

---

<a id="sql-tuning-advisor"></a>
<a id="sql-tuning"></a>
## SQL Tuning Advisor — apply a recommendation (SQL profile / index / baseline)

**Tier:** T3 (structural / plan-changing). **Gate:** `require_approval_token`. **Self-executes:** never.

Running the advisor (T2) only produces recommendations. **Accepting** a SQL profile, creating a
recommended index, or accepting a recommended baseline plan changes execution plans and is T3.

### Pre-flight checklist
- [ ] Approval token / change ticket in hand.
- [ ] You have the advisor task name (e.g. `STA_<sql_id>`) and have reviewed its report
      (`scripts/sql_tuning_advisor.sh review` or `.ps1 review`).
- [ ] You know which recommendation you are applying (profile vs index vs baseline).
- [ ] Off-peak window agreed; you can roll back.
- [ ] Capture the current plan as a back-out (see step 1).

### Diagnostics (read-only — confirm scope)
```sql
-- The recommendations on the task:
SELECT a.command, r.benefit, a.attr1
FROM   dba_advisor_actions a
       LEFT JOIN dba_advisor_recommendations r
         ON r.task_id = a.task_id AND r.rec_id = a.rec_id
WHERE  a.task_name = '&STA_TASK'
ORDER  BY r.benefit DESC NULLS LAST;

-- Current cursor + plan for the sql_id (back-out reference):
SELECT sql_id, plan_hash_value, child_number FROM v$sql WHERE sql_id = '&SQL_ID';
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('&SQL_ID', NULL, 'ALLSTATS LAST'));
```

### Back-out capture FIRST (so you can revert the plan)
```sql
-- Capture the current plan into a (disabled) baseline you can re-enable if the change regresses:
VARIABLE n NUMBER
EXEC :n := DBMS_SPM.LOAD_PLANS_FROM_CURSOR_CACHE(sql_id => '&SQL_ID');
-- Note the returned sql_handle/plan_name for rollback (#baseline-drop / ALTER ... enabled=YES).
```

### Apply — option A: accept the recommended SQL profile (19c & 23ai)
```sql
DECLARE
  v_applied PLS_INTEGER;
BEGIN
  v_applied := DBMS_SQLTUNE.ACCEPT_SQL_PROFILE(
                 task_name   => '&STA_TASK',
                 name        => '&PROFILE_NAME',     -- choose a stable, documented name
                 force_match => FALSE,
                 replace     => TRUE);
END;
/
```

### Apply — option B: create the recommended index (structural DDL)
```sql
-- Create INVISIBLE first so the optimizer ignores it until you validate, then make visible.
CREATE INDEX <owner>.<ix_name> ON <owner>.<table>(<cols>) INVISIBLE
  TABLESPACE <tbs> ONLINE;            -- ONLINE: non-blocking build (EE)
-- Validate via a session-level test:
ALTER SESSION SET optimizer_use_invisible_indexes = TRUE;  -- this session only
-- ...re-run the query, confirm the plan + timing improve...
ALTER INDEX <owner>.<ix_name> VISIBLE;
```

### Apply — option C: accept a recommended plan baseline
See `#baseline-drop` for plan-capture mechanics; accept with
`DBMS_SPM.ALTER_SQL_PLAN_BASELINE(..., attribute_name=>'enabled', attribute_value=>'YES')`.

### Verification
```sql
-- Profile present + enabled:
SELECT name, status, force_matching FROM dba_sql_profiles WHERE name = '&PROFILE_NAME';
-- New plan in use (compare plan_hash_value to the back-out reference):
SELECT sql_id, plan_hash_value, sql_profile, sql_plan_baseline
FROM   v$sql WHERE sql_id = '&SQL_ID';
SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR('&SQL_ID', NULL, 'ALLSTATS LAST'));
```

### Rollback / back-out
```sql
-- Profile: disable or drop it (plans revert to the optimizer's choice):
EXEC DBMS_SQLTUNE.ALTER_SQL_PROFILE(name => '&PROFILE_NAME', attribute_name => 'STATUS', value => 'DISABLED');
EXEC DBMS_SQLTUNE.DROP_SQL_PROFILE(name => '&PROFILE_NAME');
-- Index: drop it (or set INVISIBLE to test removal non-destructively first):
ALTER INDEX <owner>.<ix_name> INVISIBLE;     -- reversible probe
DROP   INDEX <owner>.<ix_name>;              -- structural removal
-- Baseline: re-enable the captured back-out plan you loaded above.
```

---

<a id="baseline-drop"></a>
## SQL Plan Baseline — DROP (destructive)

**Tier:** T3 (destructive — the accepted plan can be permanently lost). **Gate:** `require_approval_token`. **Self-executes:** never.

The T2 wrapper (`scripts/baseline_manage.sh/.ps1`) handles ENABLE/DISABLE/FIX/UNFIX/LOAD_*.
**DROP is excluded** and lives here because a dropped accepted plan may be unrecoverable if it
no longer exists in cursor cache or AWR.

### Pre-flight checklist
- [ ] Approval token / change ticket in hand.
- [ ] You have the exact `sql_handle` (and `plan_name`, or `ALL`).
- [ ] You have confirmed WHY the baseline is being removed (better plan exists / obsolete SQL).
- [ ] **Plan captured for back-out** (step 1) BEFORE dropping.

### Diagnostics
```sql
SELECT sql_handle, plan_name, enabled, accepted, fixed, origin, created
FROM   dba_sql_plan_baselines
WHERE  sql_handle = '&SQL_HANDLE'
ORDER  BY plan_name;
```

### Back-out capture FIRST (so you can re-create the plan)
```sql
-- 1a. Save the plan's outline/SQL text so it can be re-loaded:
SELECT b.sql_handle, b.plan_name,
       DBMS_XPLAN.DISPLAY_SQL_PLAN_BASELINE(b.sql_handle, b.plan_name, 'BASIC') AS plan
FROM   dba_sql_plan_baselines b
WHERE  b.sql_handle = '&SQL_HANDLE';

-- 1b. (Preferred) export the baseline into a staging table you keep until the change is proven:
EXEC DBMS_SPM.CREATE_STGTAB_BASELINE(table_name => 'SPM_STAGE_&SQL_HANDLE', table_owner => USER);
VARIABLE n NUMBER
EXEC :n := DBMS_SPM.PACK_STGTAB_BASELINE(table_name => 'SPM_STAGE_&SQL_HANDLE', table_owner => USER, sql_handle => '&SQL_HANDLE');
```

### Action (drop)
```sql
VARIABLE dropped NUMBER
EXEC :dropped := DBMS_SPM.DROP_SQL_PLAN_BASELINE(sql_handle => '&SQL_HANDLE', plan_name => &PLAN_OR_NULL);
PRINT dropped
```

### Verification
```sql
SELECT COUNT(*) AS remaining FROM dba_sql_plan_baselines WHERE sql_handle = '&SQL_HANDLE';
```

### Rollback / back-out
```sql
-- Re-import from the staging table captured above:
VARIABLE n NUMBER
EXEC :n := DBMS_SPM.UNPACK_STGTAB_BASELINE(table_name => 'SPM_STAGE_&SQL_HANDLE', table_owner => USER, sql_handle => '&SQL_HANDLE');
-- Or re-load from cursor cache / AWR if the plan is still there:
EXEC :n := DBMS_SPM.LOAD_PLANS_FROM_CURSOR_CACHE(sql_id => '&SQL_ID');
```

---

<a id="kill-session-escalation"></a>
## Kill session — escalation (PMON-stuck / orphaned process)

**Tier:** T3 escalation path. **Gate:** `require_approval_token` + `[SYSDBA]` where noted. **Self-executes:** never.

The normal kill (T2) is `scripts/kill_session.sh/.ps1` (`ALTER SYSTEM KILL/DISCONNECT`).
Use this runbook only when the session is `KILLED` but **stuck** (PMON cannot clean it up) and you
must terminate the OS process, or in a RAC instance where you must target a specific instance.

### Pre-flight checklist
- [ ] Approval token / change ticket in hand.
- [ ] The T2 `kill_session` ran and the row is `STATUS=KILLED` but not clearing.
- [ ] You have the SID, SERIAL#, SPID and (RAC) INST_ID; you have verified it is NOT a
      background process and NOT a critical app session you cannot lose.
- [ ] You understand killing the OS process can, in rare cases, force instance recovery —
      have a DBA on standby.

### Diagnostics
```sql
SELECT s.inst_id, s.sid, s.serial#, s.status, s.username, p.spid, s.last_call_et
FROM   gv$session s JOIN gv$process p
       ON p.addr = s.paddr AND p.inst_id = s.inst_id
WHERE  s.sid = &SID AND s.serial# = &SERIAL;
```

### Action
```sql
-- In-DB first (idempotent re-issue, immediate):
ALTER SYSTEM KILL SESSION '&SID,&SERIAL,@&INST_ID' IMMEDIATE;   -- RAC-qualified form
```
If still stuck, terminate the dedicated server OS process **on the correct node**:
```bash
# Linux [host OS, NOT via dba_ai_conn]:
kill -9 <SPID>        # orakill <ORACLE_SID> <SPID>  on Windows
```
```powershell
# Windows: use orakill (thread-based) — do NOT taskkill the whole oracle.exe:
orakill <ORACLE_SID> <SPID>
```

### Verification
```sql
SELECT COUNT(*) AS still_present FROM gv$session WHERE sid = &SID AND serial# = &SERIAL;
-- 0 == gone. Confirm no spike in 'process cleanup' or instance recovery in the alert log.
```

### Rollback / back-out
A session kill is not reversible (the app reconnects/retries). "Back-out" = confirm the
application reconnected cleanly and no uncommitted critical work was lost; review the alert log.

---

<a id="index-strategy"></a>
## Index strategy — create / drop / rebuild (structural DDL)

**Tier:** T3 (structural DDL). **Gate:** `require_approval_token`. **Self-executes:** never.

Diagnostics are read-only (`scripts/perf_diag.sh indexes --owner ...`). Creating, dropping, or
rebuilding an index is structural and changes plans.

### Pre-flight checklist
- [ ] Approval token in hand; off-peak window; space in target tablespace confirmed.
- [ ] For a DROP: confirmed unused via `DBA_INDEX_USAGE` over a representative window
      (19c/23ai) — see `version-notes.md` (this replaced legacy `V$OBJECT_USAGE`).
- [ ] For a CREATE: validated the candidate INVISIBLE first.

### Diagnostics (read-only)
```sql
-- Usage (DROP candidate must show near-zero access over a long window):
SELECT name, total_access_count, total_exec_count, last_used FROM dba_index_usage
WHERE  name = '&INDEX_NAME';
-- Definition + size (for rebuild planning):
SELECT index_name, status, blevel, leaf_blocks, clustering_factor FROM dba_indexes
WHERE  owner = '&OWNER' AND index_name = '&INDEX_NAME';
```

### Action
```sql
-- CREATE (non-blocking, validate before exposing):
CREATE INDEX &OWNER..&INDEX_NAME ON &OWNER..&TABLE(&COLS) INVISIBLE ONLINE TABLESPACE &TBS;
ALTER INDEX &OWNER..&INDEX_NAME VISIBLE;     -- after validation
-- REBUILD (online, EE):
ALTER INDEX &OWNER..&INDEX_NAME REBUILD ONLINE;
-- DROP (reversible probe first):
ALTER INDEX &OWNER..&INDEX_NAME INVISIBLE;   -- run workload; if no regression:
DROP   INDEX &OWNER..&INDEX_NAME;
```

### Verification
```sql
SELECT index_name, status, visibility, last_analyzed FROM dba_indexes
WHERE owner = '&OWNER' AND index_name = '&INDEX_NAME';
-- Confirm the intended queries pick up / no longer rely on the index (DBMS_XPLAN).
```

### Rollback / back-out
- CREATE -> `DROP INDEX`. REBUILD -> generally no back-out needed (data unchanged); if a build
  fails it leaves the index `UNUSABLE` — rebuild again or drop+recreate.
- DROP -> recreate from the captured DDL (`DBMS_METADATA.GET_DDL('INDEX','&INDEX_NAME','&OWNER')`
  saved during pre-flight). Setting INVISIBLE before DROP gives a no-data-loss test path.

---

<a id="wait-event"></a>
## Wait event analysis — remediation

**Tier:** T3 for any remediating change (parameter / structural / resource). **Gate:** `require_approval_token`. **Self-executes:** never.

`scripts/perf_diag.sh waits` is read-only. Acting on a dominant wait class is T3 because the fix is
usually a parameter change, a structural change, or a resource/IO change.

### Pre-flight checklist
- [ ] Approval token; AWR/ASH window identified; the top wait class isolated.
- [ ] You have a single hypothesis (one change at a time) and a back-out.

### Diagnostics (read-only — name the views)
```sql
-- Where DB time goes (time model + top timed events):
SELECT * FROM v$sys_time_model ORDER BY value DESC FETCH FIRST 12 ROWS ONLY;
SELECT event, total_waits, time_waited_micro/1e6 AS sec, wait_class
FROM   v$system_event WHERE wait_class <> 'Idle'
ORDER  BY time_waited_micro DESC FETCH FIRST 15 ROWS ONLY;
-- Live: who is waiting on what right now:
SELECT event, COUNT(*) FROM v$session WHERE state='WAITING' AND wait_class<>'Idle'
GROUP BY event ORDER BY 2 DESC;
-- Historical via ASH:
SELECT event, COUNT(*) FROM v$active_session_history
WHERE  sample_time > SYSTIMESTAMP - INTERVAL '30' MINUTE
GROUP  BY event ORDER BY 2 DESC FETCH FIRST 15 ROWS ONLY;
```

### Action (route by wait class — examples; pick ONE and change-control it)
- **User I/O** (`db file sequential/scattered read`): index/SQL fix (see `#index-strategy`,
  `#sql-tuning-advisor`) or storage. Avoid blanket `db_file_multiblock_read_count` changes.
- **Concurrency** (`buffer busy`, `enq: TX`): see `#latch-mutex`; reduce hot-block contention
  (reverse-key/hash partition, increase freelists/ASSM, sequence cache).
- **Commit** (`log file sync`): redo placement / LGWR — `[SYSDBA]` SPFILE/redo changes.
- **Configuration** (`free buffer waits`, `cursor: pin S`): memory sizing (`#memory-tuning`).

### Verification
Re-run the same diagnostics after the change; confirm the target wait class share dropped and DB
time improved. Compare two AWR snapshots (before/after).

### Rollback / back-out
Revert the single parameter/structural change (each linked sub-runbook has its own rollback).

---

<a id="latch-mutex"></a>
## Latch / mutex contention — remediation

**Tier:** T3. **Gate:** `require_approval_token`. **Self-executes:** never.

`scripts/perf_diag.sh latch` is read-only. Remedies (sequence cache, cursor sharing, app changes,
parameter changes) are T3.

### Pre-flight checklist
- [ ] Approval token; the specific latch/mutex isolated with its blocking SQL/object.

### Diagnostics
```sql
SELECT name, gets, misses, sleeps, ROUND(misses*100/NULLIF(gets,0),2) AS miss_pct
FROM   v$latch WHERE misses > 0 ORDER BY sleeps DESC FETCH FIRST 15 ROWS ONLY;
-- Mutex (library cache: 'cursor: pin S', 'cursor: mutex'):
SELECT mutex_type, location, sleeps, wait_time FROM v$mutex_sleep
ORDER BY sleeps DESC FETCH FIRST 15 ROWS ONLY;
-- Hot objects behind 'cache buffers chains':
SELECT * FROM v$latch_children WHERE name='cache buffers chains'
ORDER BY sleeps DESC FETCH FIRST 10 ROWS ONLY;
```

### Action (examples; one change at a time)
- `cache buffers chains` / `buffer busy` on a hot block -> reverse-key or hash-partition the
  index/table (see `#partitioning`, `#index-strategy`).
- `cursor: pin S` / `library cache` mutex from hard parsing -> fix literals (bind variables in the
  app; `cursor_sharing=FORCE` is a blunt last resort, T3 parameter change — see `#optimizer-param-tuning`).
- Sequence `enq: SQ` contention -> `ALTER SEQUENCE <seq> CACHE 1000;` (sizing per workload).

### Verification
Re-run `v$latch` / `v$mutex_sleep`; confirm sleeps for the target dropped.

### Rollback / back-out
Revert the sequence cache / parameter / structural change; each has an inverse DDL/parameter set.

---

<a id="memory-tuning"></a>
## Memory tuning — SGA / PGA resize

**Tier:** T3 (instance-affecting; may require restart). **Gate:** `require_approval_token` + `[SYSDBA]`. **Self-executes:** never.

`scripts/perf_diag.sh memory` is read-only (reads the advisories). Resizing is T3.

### Pre-flight checklist
- [ ] Approval token; current values + OS free memory recorded; `MEMORY_TARGET`/`SGA_TARGET`/
      `PGA_AGGREGATE_TARGET` strategy decided; restart window if a static change.
- [ ] Old values captured for back-out.

### Diagnostics (read-only — the advice views)
```sql
SELECT name, value FROM v$parameter
WHERE  name IN ('sga_target','sga_max_size','pga_aggregate_target','pga_aggregate_limit',
                'memory_target','memory_max_target','db_cache_size','shared_pool_size');
SELECT * FROM v$sga_target_advice ORDER BY sga_size;
SELECT * FROM v$pga_target_advice ORDER BY pga_target_for_estimate;
SELECT * FROM v$memory_target_advice ORDER BY memory_size;
SELECT component, current_size/1024/1024 AS mb FROM v$sga_dynamic_components;
```

### Action
```sql
-- Dynamic (no restart) — example PGA increase:
ALTER SYSTEM SET pga_aggregate_target = 8G   SCOPE=BOTH;
ALTER SYSTEM SET sga_target           = 24G  SCOPE=BOTH;   -- within sga_max_size
-- Static (needs restart) — sga_max_size / memory_max_target: [SYSDBA]
ALTER SYSTEM SET sga_max_size = 32G SCOPE=SPFILE;
-- then, in an agreed window, as SYSDBA:
SHUTDOWN IMMEDIATE;  STARTUP;
```

### Verification
```sql
SELECT name, value FROM v$parameter WHERE name IN ('sga_target','pga_aggregate_target','sga_max_size');
-- Re-check advisories + watch 'free buffer waits' / PGA over-alloc after the change.
SELECT * FROM v$pgastat WHERE name IN ('total PGA allocated','over allocation count');
```

### Rollback / back-out
```sql
ALTER SYSTEM SET pga_aggregate_target = <OLD> SCOPE=BOTH;
ALTER SYSTEM SET sga_target           = <OLD> SCOPE=BOTH;
-- For SPFILE/static changes, reset and restart in-window:
ALTER SYSTEM RESET sga_max_size SCOPE=SPFILE;   -- [SYSDBA] then restart
```

---

<a id="optimizer-param-tuning"></a>
## Optimizer parameter tuning (and stats restore)

**Tier:** T3 (instance/plan-wide blast radius). **Gate:** `require_approval_token`. **Self-executes:** never.

`scripts/perf_diag.sh optimizer` and `sql/optimizer_param_analysis.sql` are read-only audits.
Changing an optimizer parameter, or restoring statistics, is T3. (This is also the documented
**rollback** location for the T2 `gather_stats` / `gather_fixed_dict_stats` wrappers.)

### Pre-flight checklist
- [ ] Approval token; the exact parameter + old value recorded; scope decided
      (`SCOPE=MEMORY` to test live without persisting, vs `BOTH`).
- [ ] Prefer session-level testing before any system-level change.
- [ ] For underscore (`_`) params: documented justification + Oracle Support note.

### Diagnostics (read-only)
```sql
SELECT name, value, isdefault, ismodified FROM v$parameter
WHERE  name LIKE 'optimizer%' OR name IN ('cursor_sharing','db_file_multiblock_read_count');
-- System stats the CBO uses:
SELECT sname, pname, pval1 FROM sys.aux_stats$ ORDER BY sname, pname;
```

### Action — parameter change (test session-level first)
```sql
ALTER SESSION SET optimizer_features_enable = '19.1.0';      -- this session only (safe probe)
-- If validated, system-wide (start with MEMORY to allow instant revert):
ALTER SYSTEM  SET optimizer_features_enable = '19.1.0' SCOPE=MEMORY;
-- then persist:
ALTER SYSTEM  SET optimizer_features_enable = '19.1.0' SCOPE=BOTH;
```

### Action — restore statistics (rollback for the T2 gather wrappers)
```sql
-- Find an as-of time before the bad gather:
SELECT table_name, stats_update_time FROM dba_tab_stats_history
WHERE  owner='&OWNER' AND table_name='&TABLE' ORDER BY stats_update_time DESC;
-- Restore:
EXEC DBMS_STATS.RESTORE_TABLE_STATS('&OWNER','&TABLE', <AS_OF_TIMESTAMP>);
EXEC DBMS_STATS.RESTORE_SCHEMA_STATS('&OWNER', <AS_OF_TIMESTAMP>);
EXEC DBMS_STATS.RESTORE_DICTIONARY_STATS(<AS_OF_TIMESTAMP>);
EXEC DBMS_STATS.RESTORE_FIXED_OBJECTS_STATS(<AS_OF_TIMESTAMP>);
```

### Verification
```sql
SELECT name, value FROM v$parameter WHERE name = '&PARAM';
-- Confirm target SQL plans behave as intended (DBMS_XPLAN.DISPLAY_CURSOR).
```

### Rollback / back-out
```sql
ALTER SYSTEM SET &PARAM = '&OLD_VALUE' SCOPE=BOTH;   -- or ALTER SYSTEM RESET &PARAM SCOPE=BOTH;
-- Stats: re-run RESTORE_*_STATS to an earlier timestamp.
```

---

<a id="histogram-skew"></a>
## Histogram / data-skew remediation

**Tier:** T3 (changes optimizer cardinality across the workload). **Gate:** `require_approval_token`. **Self-executes:** never.

`sql/histogram_skew_analysis.sql` is read-only. Adding/removing a histogram or changing
`METHOD_OPT` is T3 because it changes cardinality estimates and therefore plans.

### Pre-flight checklist
- [ ] Approval token; the column + skew confirmed; the affected SQL identified.
- [ ] Current stats captured (auto-saved in stats history — restore path: `#optimizer-param-tuning`).

### Diagnostics
```sql
SELECT column_name, num_distinct, histogram, num_buckets
FROM   dba_tab_col_statistics WHERE owner='&OWNER' AND table_name='&TABLE'
ORDER  BY column_name;
SELECT endpoint_number, endpoint_value FROM dba_tab_histograms
WHERE  owner='&OWNER' AND table_name='&TABLE' AND column_name='&COL';
```

### Action
```sql
-- Add/refresh a histogram on a skewed column:
EXEC DBMS_STATS.GATHER_TABLE_STATS('&OWNER','&TABLE', method_opt => 'FOR COLUMNS SIZE AUTO &COL', cascade => FALSE);
-- Remove a misleading histogram (set bucket count to 1):
EXEC DBMS_STATS.GATHER_TABLE_STATS('&OWNER','&TABLE', method_opt => 'FOR COLUMNS SIZE 1 &COL');
-- Lock to prevent the autotask from undoing your decision:
EXEC DBMS_STATS.LOCK_TABLE_STATS('&OWNER','&TABLE');
```

### Verification
```sql
SELECT column_name, histogram, num_buckets FROM dba_tab_col_statistics
WHERE  owner='&OWNER' AND table_name='&TABLE' AND column_name='&COL';
-- Confirm cardinality estimate for the affected predicate (DBMS_XPLAN '+PREDICATE').
```

### Rollback / back-out
```sql
EXEC DBMS_STATS.RESTORE_TABLE_STATS('&OWNER','&TABLE', <AS_OF_TIMESTAMP>);   -- pre-change stats
EXEC DBMS_STATS.UNLOCK_TABLE_STATS('&OWNER','&TABLE');
```

---

<a id="parallel-exec-tuning"></a>
<a id="parallel-exec"></a>
## Parallel execution tuning

**Tier:** T3 (instance/resource-wide). **Gate:** `require_approval_token` + `[SYSDBA]` for some params. **Self-executes:** never.

`scripts/perf_diag.sh parallel` is read-only. Changing PX parameters or object DOP is T3.

### Pre-flight checklist
- [ ] Approval token; current PX parameters + downgrade rate recorded.
- [ ] CPU_COUNT / parallel_max_servers headroom checked.

### Diagnostics
```sql
SELECT name, value FROM v$parameter
WHERE  name IN ('parallel_degree_policy','parallel_max_servers','parallel_servers_target',
                'parallel_min_servers','parallel_degree_limit','cpu_count');
-- Downgrades (statistic name differs by version — see version-notes.md):
SELECT name, value FROM v$sysstat WHERE name LIKE 'Parallel operations%downgraded%';
SELECT * FROM v$px_process_sysstat;
```

### Action
```sql
ALTER SYSTEM SET parallel_degree_policy   = AUTO   SCOPE=BOTH;   -- or MANUAL/LIMITED
ALTER SYSTEM SET parallel_servers_target  = <N>    SCOPE=BOTH;
ALTER SYSTEM SET parallel_max_servers     = <N>    SCOPE=BOTH;
-- Object DOP (structural):
ALTER TABLE &OWNER..&TABLE PARALLEL <N>;     -- or NOPARALLEL
```

### Verification
```sql
SELECT name, value FROM v$parameter WHERE name LIKE 'parallel%';
-- Re-check downgrade rate after a representative workload; confirm it dropped.
```

### Rollback / back-out
```sql
ALTER SYSTEM SET parallel_degree_policy = <OLD> SCOPE=BOTH;
ALTER TABLE &OWNER..&TABLE NOPARALLEL;       -- or restore prior degree
```

---

<a id="realtime-sqlmon"></a>
## Real-time SQL monitoring — act on a monitored statement

**Tier:** T3 for any remediating action (kill / plan change). **Gate:** `require_approval_token`. **Self-executes:** never.

`sql/sqlmon_report.sql` (T1) shows the live monitor report. Acting on what it reveals (kill the
session, force a plan, add an index) is T3 and routes to the relevant runbook.

### Pre-flight checklist
- [ ] Approval token (for the remediating action chosen).
- [ ] The `sql_id` / `sql_exec_id` of the runaway statement captured.

### Diagnostics (read-only — generate/inspect the monitor report)
```sql
SELECT sql_id, sql_exec_id, status, elapsed_time/1e6 AS sec, sql_plan_hash_value
FROM   v$sql_monitor WHERE status = 'EXECUTING' ORDER BY elapsed_time DESC;
-- Full active report (HTML/ TEXT):
SELECT DBMS_SQLTUNE.REPORT_SQL_MONITOR(sql_id => '&SQL_ID', type => 'TEXT', report_level => 'ALL') FROM dual;
SELECT DBMS_SQL_MONITOR.REPORT_SQL_MONITOR(sql_id => '&SQL_ID', type => 'ACTIVE') FROM dual;   -- 19c+/23ai
```

### Action (route)
- Runaway must be stopped now -> `#kill-session-escalation` (or the T2 `kill_session` wrapper).
- Bad plan must be corrected -> `#sql-tuning-advisor` (profile/baseline) or `#index-strategy`.

### Verification
Re-query `v$sql_monitor`; confirm the statement finished/was terminated and the corrective
action took effect (new plan_hash_value, or session gone).

### Rollback / back-out
Per the routed sub-runbook (profile drop / index drop / N/A for a kill).

---

<a id="database-replay"></a>
## Database Replay (workload capture & replay)

**Tier:** T3 (capture marks production; replay must target a TEST/restored system). **Gate:** `require_approval_token` + `[SYSDBA]` where noted. **Self-executes:** never.

**License:** Real Application Testing. Capture runs on the **production source**; replay runs on a
**separate test database restored to the capture-start SCN** — never replay against production.

### Pre-flight checklist
- [ ] Approval token; RAT license confirmed.
- [ ] Capture directory (OS path) created + writable; enough space for the workload.
- [ ] A test target restored to (or before) the capture start point is available for replay.
- [ ] Change window agreed; capture has measurable overhead.

### Diagnostics (status views)
```sql
SELECT id, name, status, start_time, end_time, dir_path FROM dba_workload_captures ORDER BY id DESC;
SELECT id, name, status, capture_id FROM dba_workload_replays ORDER BY id DESC;
```

### Action — capture (on PRODUCTION source) [SYSDBA for the directory/restart steps]
```sql
-- 1. Directory object pointing at an empty OS dir:
CREATE OR REPLACE DIRECTORY capture_dir AS '/u01/wcr/capture';   -- [SYSDBA]
-- 2. Start capture (optionally with filters):
BEGIN
  DBMS_WORKLOAD_CAPTURE.START_CAPTURE(
    name => '&CAP_NAME', dir => 'CAPTURE_DIR', duration => NULL);   -- NULL = until FINISH
END;
/
-- 3. ... run the representative workload ...
-- 4. Finish:
EXEC DBMS_WORKLOAD_CAPTURE.FINISH_CAPTURE;
```

### Action — replay (on the TEST target, restored to capture-start SCN)
```sql
-- 1. Make the capture visible + process it on the test system:
CREATE OR REPLACE DIRECTORY replay_dir AS '/u01/wcr/capture';     -- [SYSDBA]
EXEC DBMS_WORKLOAD_REPLAY.PROCESS_CAPTURE(capture_dir => 'REPLAY_DIR');
-- 2. Initialize, prepare, then start (after launching wrc replay clients at the OS):
EXEC DBMS_WORKLOAD_REPLAY.INITIALIZE_REPLAY(replay_name => '&REP_NAME', replay_dir => 'REPLAY_DIR');
EXEC DBMS_WORKLOAD_REPLAY.PREPARE_REPLAY(synchronization => TRUE);
-- OS: wrc system/<wallet> mode=replay replaydir=/u01/wcr/capture   (one or more clients)
EXEC DBMS_WORKLOAD_REPLAY.START_REPLAY;
```

### Verification
```sql
SELECT id, name, status FROM dba_workload_replays ORDER BY id DESC FETCH FIRST 5 ROWS ONLY;
-- Compare via the replay report:
SELECT DBMS_WORKLOAD_REPLAY.REPORT(replay_id => &REP_ID, format => DBMS_WORKLOAD_REPLAY.TYPE_TEXT) FROM dual;
```

### Rollback / back-out
- Capture: `DBMS_WORKLOAD_CAPTURE.FINISH_CAPTURE` stops marking; delete the capture dir to discard.
  No production data is changed by capture.
- Replay: it runs only on the disposable test target — discard/flashback or re-restore that
  database. Never run replay against production, so there is nothing to revert on prod.

---

<a id="partitioning"></a>
<a id="partitioning-strategy"></a>
## Partitioning strategy design — convert / split / merge (structural DDL)

**Tier:** T3 (structural DDL; large objects, long-running). **Gate:** `require_approval_token`. **Self-executes:** never.

`sql/partition_analysis.sql` (T1) is inventory/diagnosis only. Converting a heap table to
partitioned, or splitting/merging/adding/dropping partitions, is structural DDL = T3.

### Pre-flight checklist
- [ ] Approval token; off-peak window; space for a copy (online redefinition needs an interim copy).
- [ ] Access pattern analysed -> partition key + scheme chosen (range/list/hash/interval/composite).
- [ ] Local vs global index strategy decided; dependent objects (views, FKs) inventoried.
- [ ] Full back-out plan (the original table is preserved until cutover for redefinition).

### Diagnostics (read-only)
```sql
SELECT table_name, partitioning_type, subpartitioning_type, partition_count
FROM   dba_part_tables WHERE owner='&OWNER' AND table_name='&TABLE';
SELECT partition_name, num_rows, blocks, high_value FROM dba_tab_partitions
WHERE  table_owner='&OWNER' AND table_name='&TABLE' ORDER BY partition_position;
SELECT segment_name, partition_name, bytes/1024/1024 AS mb FROM dba_segments
WHERE  owner='&OWNER' AND segment_name='&TABLE';
```

### Action — convert a non-partitioned table online (DBMS_REDEFINITION; 19c & 23ai)
```sql
-- 1. Verify the table can be redefined:
EXEC DBMS_REDEFINITION.CAN_REDEF_TABLE('&OWNER','&TABLE', DBMS_REDEFINITION.CONS_USE_ROWID);
-- 2. Create the interim partitioned table (example: monthly INTERVAL range on ORDER_DATE):
CREATE TABLE &OWNER..&TABLE._INT (... same columns ...)
  PARTITION BY RANGE (order_date) INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))
  ( PARTITION p0 VALUES LESS THAN (DATE '2020-01-01') );
-- 3. Start, copy deps, finish:
EXEC DBMS_REDEFINITION.START_REDEF_TABLE('&OWNER','&TABLE','&TABLE._INT', options_flag => DBMS_REDEFINITION.CONS_USE_ROWID);
DECLARE n PLS_INTEGER; BEGIN
  DBMS_REDEFINITION.COPY_TABLE_DEPENDENTS('&OWNER','&TABLE','&TABLE._INT', copy_indexes=>DBMS_REDEFINITION.CONS_ORIG_PARAMS, num_errors=>n);
END;/
EXEC DBMS_REDEFINITION.SYNC_INTERIM_TABLE('&OWNER','&TABLE','&TABLE._INT');
EXEC DBMS_REDEFINITION.FINISH_REDEF_TABLE('&OWNER','&TABLE','&TABLE._INT');   -- brief lock at cutover
-- 23ai alternative for an existing table: ALTER TABLE ... MODIFY PARTITION BY ... ONLINE;
```

### Action — maintain partitions
```sql
ALTER TABLE &OWNER..&TABLE SPLIT PARTITION pmax AT (DATE '2026-01-01') INTO (PARTITION p2025, PARTITION pmax) ONLINE;
ALTER TABLE &OWNER..&TABLE MERGE PARTITIONS p_q1, p_q2 INTO PARTITION p_h1 ONLINE;
ALTER TABLE &OWNER..&TABLE ADD   PARTITION p_new VALUES LESS THAN (DATE '2027-01-01');
ALTER TABLE &OWNER..&TABLE DROP  PARTITION p_old UPDATE INDEXES;   -- destructive: data in p_old removed
```

### Verification
```sql
SELECT partitioning_type, partition_count FROM dba_part_tables WHERE owner='&OWNER' AND table_name='&TABLE';
SELECT partition_name, num_rows FROM dba_tab_partitions WHERE table_owner='&OWNER' AND table_name='&TABLE'
ORDER BY partition_position;
SELECT index_name, status FROM dba_indexes WHERE owner='&OWNER' AND table_name='&TABLE';   -- no UNUSABLE
```

### Rollback / back-out
- Online redefinition: before `FINISH_REDEF_TABLE` you can
  `DBMS_REDEFINITION.ABORT_REDEF_TABLE('&OWNER','&TABLE','&TABLE._INT')` and drop the interim table —
  the original is untouched. After finish, the old data lives in the (now interim-named) original
  until you drop it; rename back if needed.
- SPLIT/MERGE/ADD are reversible with the inverse op. **DROP PARTITION removes data** — only run it
  with a verified backup/export of that partition (data-pump or CTAS to an archive table first).
