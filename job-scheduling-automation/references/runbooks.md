# Oracle DBA - Job Scheduling & Automation: TIER-3 Runbooks (PLAN-ONLY)

> **STOP. READ THIS HEADER BEFORE ANY ACTION.**
>
> **EVERY procedure in this file is TIER 3 (DESTRUCTIVE / STRUCTURAL / IRREVERSIBLE-ish).**
> Per the `oracle-dba-common` autonomy policy (max self-execute tier = **T2**):
>
> - These procedures **MUST NOT be auto-executed** by any agent, script, scheduler, or tool.
> - There is **no `.sh` / `.ps1`** that performs any of these actions. By design. The
>   T2 wrappers in `scripts/` deliberately REFUSE drops/forced-runs and point here.
> - Each one requires a **human-supplied approval token / change ticket** at runtime,
>   enforced by `require_approval_token` (Bash) / `Require-ApprovalToken` (PowerShell).
> - Workflow: **a human reads the runbook, completes the pre-flight checklist, obtains
>   an approval token, then runs the exact commands below by hand.** "When in doubt, runbook."
>
> If you are an automated agent: your only sanctioned action here is to **PRINT the
> relevant runbook section** and **STOP** with exit code `EX_APPROVAL` (6) until a
> human supplies a valid token. Do not connect, do not drop, do not force a run.

---

## Conventions used in this file (from `oracle-dba-common`)

- **In-DB / SQLcl work** goes through the SQLcl MCP server using the saved named
  connection **`dba_ai_conn`** (wallet-backed). Never SYS/SYSTEM **unless a step
  below explicitly says `AS SYSDBA`** (only the CDB-wide job-log purge / data-dictionary
  recovery cases need it). When SYSDBA is required, the operator supplies that
  privileged connection **interactively** - it is never the default and never auto-executed.
- **Host / OS work** (cron, Windows Task Scheduler, file cleanup of scheduler external-job
  output) cannot go through SQLcl MCP - it is run by the operator on the host shell, logged
  with `log_event jobs <task> T3 ...`.
- **Secrets**: Oracle Wallet / external password store only. No plaintext in argv, env,
  files, or these runbooks. Scheduler external-job CREDENTIALS are created via
  `DBMS_CREDENTIAL.CREATE_CREDENTIAL` resolving the OS password **from the wallet / a
  secured prompt** - never a literal in these pages. Placeholders like `<JOB_OWNER>` are
  values you substitute, not secrets.
- **Logging**: log each significant manual step with
  `log_event jobs <task> T3 false <outcome> ...`. Canonical log paths:
  - Linux:   `/var/log/oracle-dba/jobs/jobs.log`
  - Windows: `C:/ProgramData/oracle-dba/logs/jobs/jobs.log`
- **Approval gate (every section)**. Reference gate call (Bash):

  ```bash
  . "$(dirname "$0")/../../_common/scripts/lib.sh"
  require_approval_token jobs <task-id> \
    ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#<anchor>" \
    "$ODB_APPROVAL_TOKEN"   # e.g. CHG0123456 via --token / env; NEVER hardcode
  # rc=6 (EX_APPROVAL) => blocked: print this runbook and stop. rc=0 => operator authorised.
  ```

  PowerShell equivalent:

  ```powershell
  . "$PSScriptRoot/../../_common/scripts/lib.ps1"
  Require-ApprovalToken -Skill jobs -Task <task-id> `
    -RunbookPath ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#<anchor>" `
    -Token $env:ODB_APPROVAL_TOKEN
  ```

  The token is **never logged**. A placeholder (`""`, `TODO`, `CHANGE_ME`, `none`) is
  rejected with `EX_APPROVAL` (6).
- **Versions**: commands are validated for **Oracle 19c** and **23ai**, EE, single-instance
  **and** Data Guard, on-prem. Per-version deltas are flagged inline and summarised in
  `references/version-notes.md`. DBMS_SCHEDULER syntax is identical across both releases;
  deltas here are operational (multitenant scope, Data Guard role), not syntactic.

### Universal pre-flight checklist (applies to EVERY runbook below)

Do **all** of these before substituting values or running anything:

1. [ ] **Change ticket / approval token** obtained and recorded (e.g. `CHG0123456`).
       Maintenance window confirmed if the job/chain is business-critical.
2. [ ] **Right environment**: triple-check `ORACLE_SID` / `ORACLE_HOME` / the connected
       **container** (CDB root vs PDB). 23ai is CDB-only; pick the correct PDB scope.
       Dropping a job in the wrong container is the classic mistake.
3. [ ] **Object identified exactly**: confirm `owner.job_name` (or chain/program/credential
       name) with the inventory query in each section before acting. Names can collide
       across schemas.
4. [ ] **Dependency map captured**: is the job referenced by a chain step? Is the program
       referenced by a chain or another job? Is the credential used by other external jobs?
       (Queries provided per section.) Never drop something still referenced.
5. [ ] **Current definition exported for rollback** via `DBMS_METADATA.GET_DDL('PROCOBJ', ...)`
       - see the "Capture rollback DDL" step. Save it to your change record so you can
       recreate the object exactly.
6. [ ] **Not currently RUNNING**: check `DBA_SCHEDULER_RUNNING_JOBS` /
       `DBA_SCHEDULER_RUNNING_CHAINS`. Decide stop-vs-wait deliberately; do not yank a
       live run blindly.
7. [ ] **Data Guard awareness**: scheduler metadata is part of the database and is shipped
       to physical standbys via redo - you make the change on the **PRIMARY** only. Do not
       attempt DBMS_SCHEDULER DDL on a read-only physical standby (it will fail / is wrong
       place). On a logical standby or Active Data Guard read-only, confirm the role first.
8. [ ] **Diagnosis done first**: for any failure-driven action, you have already run
       `scripts/job_failure.sh diagnose ...` and understand the root cause. Do not drop or
       force-run to "make the error go away".
9. [ ] **Rollback/abort plan open** in front of you (each section has one).

---

## Table of contents (all TIER 3)

| # | Runbook | Anchor | Focus |
|---|---------|--------|-------|
| 1 | Drop a scheduler job | [`#job-drop`](#job-drop) | `DBMS_SCHEDULER.DROP_JOB` |
| 2 | Drop a job chain | [`#chain-drop`](#chain-drop) | `DROP_CHAIN` (+ rules/steps) |
| 3 | Drop a scheduler program | [`#program-drop`](#program-drop) | `DROP_PROGRAM` |
| 4 | Force / stop an immediate job run | [`#force-run`](#force-run) | `RUN_JOB(force)`, `STOP_JOB` |
| 5 | Build a complex (multi-step / DAG) chain | [`#chain-build`](#chain-build) | beyond the 2-step T2 template |
| 6 | Create a scheduler credential (external jobs) | [`#credential-create`](#credential-create) | `DBMS_CREDENTIAL.CREATE_CREDENTIAL` |
| 7 | Purge scheduler job logs beyond policy | [`#log-purge`](#log-purge) | `PURGE_LOG`, log retention |
| 8 | Migrate a legacy `DBMS_JOB` to DBMS_SCHEDULER | [`#dbmsjob-migrate`](#dbmsjob-migrate) | 23ai desupport remediation |

---

<a id="job-drop"></a>
## 1. Drop a scheduler job - TIER 3

**Anchor:** `#job-drop` · **task-id:** `job-drop`

### When it applies
A scheduler job must be permanently removed (decommissioned feature, replaced job,
mistaken creation). This is **destructive and not reversible** except by recreating the
job from saved DDL. The T2 `create_scheduler_job` / `create_external_job` wrappers
deliberately never drop - they point here.

### Pre-flight (in addition to the universal checklist)
1. [ ] Confirm the exact job and that it is the one you mean:
   ```sql
   -- via dba_ai_conn (read-only)
   SELECT owner, job_name, job_type, state, enabled, job_class,
          NVL(program_name,'(inline)') program_name
   FROM   dba_scheduler_jobs
   WHERE  owner = UPPER('<JOB_OWNER>') AND job_name = UPPER('<JOB_NAME>');
   ```
2. [ ] Confirm it is **not currently running**:
   ```sql
   SELECT owner, job_name, session_id, elapsed_time
   FROM   dba_scheduler_running_jobs
   WHERE  owner = UPPER('<JOB_OWNER>') AND job_name = UPPER('<JOB_NAME>');
   ```
   If running, decide via [`#force-run`](#force-run) (STOP_JOB) whether to let it finish
   or stop it first. `DROP_JOB ... force=>TRUE` will stop a running job - use knowingly.
3. [ ] **Capture rollback DDL** (save to the change record):
   ```sql
   SET LONG 200000 PAGESIZE 0 LINESIZE 32767
   SELECT DBMS_METADATA.GET_DDL('PROCOBJ','<JOB_NAME>','<JOB_OWNER>') FROM dual;
   ```
   (`PROCOBJ` returns the scheduler-object DDL on 19c and 23ai.)

### Approval gate
```bash
require_approval_token jobs job-drop \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#job-drop" \
  "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical on 19c and 23ai)
Connected to the correct container as the job owner (or a user with
`CREATE ANY JOB`/`MANAGE SCHEDULER`); **not** SYS unless your security model requires it.

```sql
-- Option A (preferred): disable first so any imminent fire is suppressed, verify, then drop.
EXEC DBMS_SCHEDULER.DISABLE(name => '<JOB_OWNER>.<JOB_NAME>', force => TRUE);

-- Verify disabled and not running, THEN drop:
EXEC DBMS_SCHEDULER.DROP_JOB(job_name => '<JOB_OWNER>.<JOB_NAME>', force => FALSE);
```

**Decision branch - job is currently running and must go now:**
```sql
-- force=>TRUE stops the running instance and drops. Use only when a clean stop is acceptable.
EXEC DBMS_SCHEDULER.DROP_JOB(job_name => '<JOB_OWNER>.<JOB_NAME>', force => TRUE);
```

**Decision branch - drop MANY jobs (comma-separated list / job class):**
```sql
EXEC DBMS_SCHEDULER.DROP_JOB(job_name => '<OWNER>.<JOB1>, <OWNER>.<JOB2>', force => TRUE);
```

### Verification
```sql
SELECT COUNT(*) AS still_present
FROM   dba_scheduler_jobs
WHERE  owner = UPPER('<JOB_OWNER>') AND job_name = UPPER('<JOB_NAME>');   -- expect 0
```
Then run `scripts/checks/check_scheduler_jobs.sh` to confirm the inventory is clean.

### Rollback / abort
- **Before the drop**: just re-`ENABLE` the job (`DBMS_SCHEDULER.ENABLE`) - nothing lost.
- **After the drop**: recreate from the DDL you captured in pre-flight step 3, then
  `ENABLE`. There is no undrop; the saved DDL is your only rollback.
- Log: `log_event jobs job-drop T3 false ok job=<OWNER>.<NAME> -- "dropped per CHG..."`.

---

<a id="chain-drop"></a>
## 2. Drop a job chain - TIER 3

**Anchor:** `#chain-drop` · **task-id:** `chain-drop`

### When it applies
A DBMS_SCHEDULER **chain** (and its steps/rules) must be removed. Destructive; the
`configure_chain` T2 wrapper never drops and points here.

### Pre-flight (additions)
1. [ ] Inventory the chain, its steps and rules (save for rollback):
   ```sql
   SELECT owner, chain_name, number_of_steps, enabled, rule_set_name
   FROM   dba_scheduler_chains
   WHERE  owner = UPPER('<CHAIN_OWNER>') AND chain_name = UPPER('<CHAIN_NAME>');

   SELECT step_name, program_name, inner_chain_name, event_schedule_name
   FROM   dba_scheduler_chain_steps
   WHERE  owner = UPPER('<CHAIN_OWNER>') AND chain_name = UPPER('<CHAIN_NAME>')
   ORDER  BY step_name;

   SELECT rule_name, condition, action
   FROM   dba_scheduler_chain_rules
   WHERE  owner = UPPER('<CHAIN_OWNER>') AND chain_name = UPPER('<CHAIN_NAME>')
   ORDER  BY rule_name;
   ```
2. [ ] Find **jobs that USE this chain** (job_type=CHAIN, job_action=chain name) - drop or
   repoint those first:
   ```sql
   SELECT owner, job_name FROM dba_scheduler_jobs
   WHERE  job_type = 'CHAIN'
     AND  job_action = UPPER('<CHAIN_OWNER>.<CHAIN_NAME>');
   ```
3. [ ] Confirm not running: `DBA_SCHEDULER_RUNNING_CHAINS`.
4. [ ] Capture DDL: `SELECT DBMS_METADATA.GET_DDL('PROCOBJ','<CHAIN_NAME>','<CHAIN_OWNER>') FROM dual;`

### Approval gate
```bash
require_approval_token jobs chain-drop \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#chain-drop" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai)
```sql
-- Disable so no new chain instance starts:
EXEC DBMS_SCHEDULER.DISABLE(name => '<CHAIN_OWNER>.<CHAIN_NAME>', force => TRUE);

-- Drop the chain. force=>TRUE also drops dependent rules/steps and stops running instances.
EXEC DBMS_SCHEDULER.DROP_CHAIN(chain_name => '<CHAIN_OWNER>.<CHAIN_NAME>', force => TRUE);
```
**Granular branch** (remove specific rules/steps but KEEP the chain):
```sql
EXEC DBMS_SCHEDULER.DROP_CHAIN_RULE('<CHAIN_OWNER>.<CHAIN_NAME>', '<RULE_NAME>');
EXEC DBMS_SCHEDULER.DROP_CHAIN_STEP('<CHAIN_OWNER>.<CHAIN_NAME>', '<STEP_NAME>');
```

### Verification
```sql
SELECT COUNT(*) FROM dba_scheduler_chains
WHERE owner = UPPER('<CHAIN_OWNER>') AND chain_name = UPPER('<CHAIN_NAME>');  -- expect 0
```
Run `scripts/configure_chain.sh status --owner <CHAIN_OWNER> --name <CHAIN_NAME>` - expect empty.

### Rollback / abort
- Before drop: `ENABLE` the chain.
- After drop: recreate from captured DDL (or re-run `configure_chain.sh configure ...` for
  the 2-step template, then add extra steps/rules per [`#chain-build`](#chain-build)).

---

<a id="program-drop"></a>
## 3. Drop a scheduler program - TIER 3

**Anchor:** `#program-drop` · **task-id:** `program-drop`

### When it applies
Remove a `DBA_SCHEDULER_PROGRAMS` program object. Risk: programs are referenced by jobs
and chain steps; dropping one in use breaks them.

### Pre-flight (additions)
1. [ ] **Find references before dropping** (jobs and chain steps that use the program):
   ```sql
   SELECT owner, job_name FROM dba_scheduler_jobs
   WHERE  program_name = UPPER('<PROGRAM_NAME>');

   SELECT owner, chain_name, step_name FROM dba_scheduler_chain_steps
   WHERE  program_name = UPPER('<PROGRAM_NAME>')
      OR  owner||'.'||program_name = UPPER('<PROGRAM_OWNER>.<PROGRAM_NAME>');
   ```
   If any rows return, repoint or drop those first - **do not** force-drop a referenced program.
2. [ ] Capture DDL: `SELECT DBMS_METADATA.GET_DDL('PROCOBJ','<PROGRAM_NAME>','<PROGRAM_OWNER>') FROM dual;`

### Approval gate
```bash
require_approval_token jobs program-drop \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#program-drop" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai)
```sql
EXEC DBMS_SCHEDULER.DISABLE(name => '<PROGRAM_OWNER>.<PROGRAM_NAME>', force => TRUE);
-- force=>FALSE refuses if still referenced (safe). Only use force=>TRUE after repointing refs.
EXEC DBMS_SCHEDULER.DROP_PROGRAM(program_name => '<PROGRAM_OWNER>.<PROGRAM_NAME>', force => FALSE);
```

### Verification
```sql
SELECT COUNT(*) FROM dba_scheduler_programs
WHERE owner = UPPER('<PROGRAM_OWNER>') AND program_name = UPPER('<PROGRAM_NAME>');  -- expect 0
```

### Rollback / abort
- Recreate from captured DDL; re-enable. Re-point jobs/chain-steps if you changed them.

---

<a id="force-run"></a>
## 4. Force / stop an immediate job run - TIER 3

**Anchor:** `#force-run` · **task-id:** `force-run`

### When it applies
You must run a job **now** out of band (`RUN_JOB`) or stop a runaway/stuck run (`STOP_JOB`).
This is T3 because an out-of-schedule run of a mutating job (ETL, purge, DDL) can change
data or contend with production, and stopping a live job can leave partial work.

### Pre-flight (additions)
1. [ ] Understand exactly what the job DOES (its `job_action` / program) and whether an
       extra/early run is **safe and idempotent**. If it is not idempotent, treat as a data
       change and get the matching approval/backup.
2. [ ] Check current run state (`DBA_SCHEDULER_RUNNING_JOBS`) and recent history
       (`scripts/job_failure.sh diagnose --owner <O> --name <J>`).
3. [ ] For STOP: know whether the job is `restartable` and what partial-work cleanup is needed.

### Approval gate
```bash
require_approval_token jobs force-run \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#force-run" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai)
**Run now (synchronous - blocks the session, returns the job's outcome):**
```sql
EXEC DBMS_SCHEDULER.RUN_JOB(job_name => '<JOB_OWNER>.<JOB_NAME>', use_current_session => FALSE);
```
*(`use_current_session=>TRUE` runs inline in your session and surfaces errors directly -
useful for one-off debugging; `FALSE` runs in a slave process like the scheduler would.)*

**Stop a running job (graceful first, then forced):**
```sql
-- Graceful: signals the job to stop at the next safe point.
EXEC DBMS_SCHEDULER.STOP_JOB(job_name => '<JOB_OWNER>.<JOB_NAME>', force => FALSE);

-- If it will not stop, force (kills the slave; requires MANAGE SCHEDULER). Last resort.
EXEC DBMS_SCHEDULER.STOP_JOB(job_name => '<JOB_OWNER>.<JOB_NAME>', force => TRUE);
```

### Verification
```sql
-- After RUN_JOB: confirm a fresh run-detail row with the expected status.
SELECT log_date, status, error#
FROM   dba_scheduler_job_run_details
WHERE  owner = UPPER('<JOB_OWNER>') AND job_name = UPPER('<JOB_NAME>')
ORDER  BY log_date DESC FETCH FIRST 3 ROWS ONLY;

-- After STOP_JOB: confirm no longer in running jobs.
SELECT COUNT(*) FROM dba_scheduler_running_jobs
WHERE owner = UPPER('<JOB_OWNER>') AND job_name = UPPER('<JOB_NAME>');  -- expect 0
```

### Rollback / abort
- A forced STOP may leave partial work - run the job's own cleanup / reconcile step, or
  restore from the pre-change backup if it mutated data. A forced extra RUN cannot be
  "un-run"; rely on the job's idempotency or restore from backup.

---

<a id="chain-build"></a>
## 5. Build a complex (multi-step / DAG) chain - TIER 3

**Anchor:** `#chain-build` · **task-id:** `chain-build`

### When it applies
You need a chain beyond the canonical 2-step linear template that the T2
`configure_chain` wrapper builds (parallel branches, fan-out/fan-in, conditional
branches, nested chains, error-handler steps). Authoring arbitrary rule logic is a design
task with real blast radius (a wrong rule can hang or loop a chain), so it is human-driven.

### Pre-flight (additions)
1. [ ] **Diagram the DAG** (steps, success/error edges, start, end, any parallelism) and
       confirm every referenced program already exists (`DBA_SCHEDULER_PROGRAMS`).
2. [ ] Decide error handling: every step needs a reachable terminal path or the chain hangs.

### Approval gate
```bash
require_approval_token jobs chain-build \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#chain-build" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai) - worked example: fan-out then join
```sql
BEGIN
  DBMS_SCHEDULER.CREATE_CHAIN(chain_name => '<OWNER>.<CHAIN>', comments => 'fan-out/join ETL');

  -- Steps (each references an EXISTING program):
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP('<OWNER>.<CHAIN>', 'EXTRACT',  '<OWNER>.PRG_EXTRACT');
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP('<OWNER>.<CHAIN>', 'LOAD_A',   '<OWNER>.PRG_LOAD_A');
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP('<OWNER>.<CHAIN>', 'LOAD_B',   '<OWNER>.PRG_LOAD_B');
  DBMS_SCHEDULER.DEFINE_CHAIN_STEP('<OWNER>.<CHAIN>', 'PUBLISH',  '<OWNER>.PRG_PUBLISH');

  -- Rules:
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE('<OWNER>.<CHAIN>', 'TRUE', 'START EXTRACT', 'R_START');
  -- fan-out: after EXTRACT succeeds, start BOTH loaders in parallel
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE('<OWNER>.<CHAIN>',
     'EXTRACT SUCCEEDED', 'START LOAD_A, LOAD_B', 'R_FANOUT');
  -- join: PUBLISH only after BOTH loaders complete successfully
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE('<OWNER>.<CHAIN>',
     'LOAD_A SUCCEEDED AND LOAD_B SUCCEEDED', 'START PUBLISH', 'R_JOIN');
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE('<OWNER>.<CHAIN>', 'PUBLISH SUCCEEDED', 'END', 'R_DONE');
  -- error terminal: any step error ends the chain non-zero (so it does not hang)
  DBMS_SCHEDULER.DEFINE_CHAIN_RULE('<OWNER>.<CHAIN>',
     'EXTRACT ERROR OR LOAD_A ERROR OR LOAD_B ERROR OR PUBLISH ERROR', 'END 1', 'R_FAIL');

  DBMS_SCHEDULER.ENABLE('<OWNER>.<CHAIN>');
END;
/
```
**Decision branches:**
- *Conditional path*: use a step that returns a value and a rule like
  `STEP_X COMPLETED AND STEP_X.ERROR_CODE = 0`.
- *Nested chain step*: `DEFINE_CHAIN_STEP(..., step_name, NULL, NULL)` with the inner-chain
  variant, or set the step's `inner_chain_name` attribute.
- *Long-running steps*: set chain `evaluation_interval` so rules are re-evaluated periodically.

### Verification
```sql
SELECT rule_name, condition, action FROM dba_scheduler_chain_rules
WHERE owner = UPPER('<OWNER>') AND chain_name = UPPER('<CHAIN>');
```
Then attach a `job_type=CHAIN` job and TEST it in non-prod first (`RUN_JOB`), watching
`DBA_SCHEDULER_RUNNING_CHAINS` to confirm the steps fire and the chain reaches END.

### Rollback / abort
- A half-built chain: drop it ([`#chain-drop`](#chain-drop)) and rebuild. Never leave a chain
  enabled with an unreachable terminal path (it will hang the job indefinitely).

---

<a id="credential-create"></a>
## 6. Create a scheduler credential (for external jobs) - TIER 3

**Anchor:** `#credential-create` · **task-id:** `credential-create`

### When it applies
An external (OS) job needs a CREDENTIAL that does not yet exist. The T2
`create_external_job` wrapper REQUIRES a pre-existing credential and refuses to create
one - because creating a credential involves an **OS account password**, which is
sensitive and must come from the wallet / a secured prompt, never from automation argv.

### Pre-flight (additions)
1. [ ] Identify the **least-privilege OS account** the external job should run as (NOT the
       Oracle software owner unless unavoidable). Confirm with the OS/security team.
2. [ ] Obtain the OS password through the **Oracle Wallet / secured channel** - never paste
       it into a script, ticket, or these notes.

### Approval gate
```bash
require_approval_token jobs credential-create \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#credential-create" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai)
Run **interactively** so the password is supplied at the prompt and not stored. Use a SQLcl
substitution bind or an `ACCEPT ... HIDE` prompt - do not echo the password.
```sql
ACCEPT os_user   CHAR PROMPT 'OS username: '
ACCEPT os_pass   CHAR PROMPT 'OS password: ' HIDE

BEGIN
  DBMS_CREDENTIAL.CREATE_CREDENTIAL(
    credential_name => '<CREDENTIAL_NAME>',
    username        => '&os_user',
    password        => '&os_pass',
    comments        => 'external-job OS credential - created per CHG<ticket>');
END;
/
UNDEFINE os_pass
```
> 19c/23ai note: `DBMS_CREDENTIAL.CREATE_CREDENTIAL` is the supported API on both. The
> legacy `DBMS_SCHEDULER.CREATE_CREDENTIAL` is deprecated - do not use it.

Grant the job owner permission to use it if needed:
```sql
EXEC DBMS_SCHEDULER.GRANT_RBAC_ROLE; -- (only if your model uses scheduler RBAC roles)
GRANT EXECUTE ON <CREDENTIAL_NAME> TO <JOB_OWNER>;   -- credential is a securable object
```

### Verification
```sql
SELECT credential_name, username, enabled
FROM   dba_scheduler_credentials
WHERE  credential_name = UPPER('<CREDENTIAL_NAME>');   -- expect 1 row, enabled=TRUE
```
Now the T2 `create_external_job` wrapper's credential precheck will pass.

### Rollback / abort
- `EXEC DBMS_CREDENTIAL.DROP_CREDENTIAL('<CREDENTIAL_NAME>', force=>FALSE);` (force refuses
  if still referenced by a job). Rotate the OS password if it may have been exposed.

---

<a id="log-purge"></a>
## 7. Purge scheduler job logs beyond policy - TIER 3

**Anchor:** `#log-purge` · **task-id:** `log-purge`

### When it applies
`DBA_SCHEDULER_JOB_LOG` / `DBA_SCHEDULER_JOB_RUN_DETAILS` have grown large and you need a
one-off purge beyond the normal automatic class retention (default 30 days). Destructive
because it **deletes audit/history** of job execution - confirm retention/compliance first.

### Pre-flight (additions)
1. [ ] Confirm the **retention requirement** (compliance may mandate keeping run history).
2. [ ] Prefer adjusting the **job-class `log_history`** attribute (the supported, ongoing
       control) over an ad-hoc mass purge. Inspect current logging:
   ```sql
   SELECT job_class_name, logging_level, log_history FROM dba_scheduler_job_classes;
   ```

### Approval gate
```bash
require_approval_token jobs log-purge \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#log-purge" "$ODB_APPROVAL_TOKEN"
```

### Procedure (identical 19c / 23ai)
**Preferred - set ongoing retention on the class (days), then let auto-purge work:**
```sql
EXEC DBMS_SCHEDULER.SET_ATTRIBUTE('<JOB_CLASS>', 'log_history', 14);   -- keep 14 days
```
**One-off purge (use sparingly):**
```sql
-- Purge everything older than N days across all jobs:
EXEC DBMS_SCHEDULER.PURGE_LOG(log_history => 7);

-- Or purge for one job/class only:
EXEC DBMS_SCHEDULER.PURGE_LOG(log_history => 0, which_log => 'JOB_AND_RUN_DETAILS_LOG',
                              job_name => '<JOB_OWNER>.<JOB_NAME>');
```
> SYSDBA is NOT required for purging your own/class logs; a user with `MANAGE SCHEDULER`
> can purge globally. Connect with that privilege, not SYS, unless your model requires it.

### Verification
```sql
SELECT MIN(log_date) AS oldest_remaining, COUNT(*) AS rows_left
FROM   dba_scheduler_job_log;
```

### Rollback / abort
- **None.** Purged log history is gone. This is why retention/compliance must be confirmed
  in pre-flight and why the class `log_history` approach (which keeps a defined window) is
  preferred over ad-hoc mass purges.

---

<a id="dbmsjob-migrate"></a>
## 8. Migrate a legacy DBMS_JOB to DBMS_SCHEDULER - TIER 3

**Anchor:** `#dbmsjob-migrate` · **task-id:** `dbmsjob-migrate`

### When it applies
Monitoring found a legacy `DBMS_JOB` job (visible in `DBA_JOBS`). `DBMS_JOB` is deprecated
and **desupported in 23ai** - it must be migrated to DBMS_SCHEDULER before/at upgrade.
Structural change to how the job runs, so human-driven.

### Pre-flight (additions)
1. [ ] Inventory legacy jobs and capture their `what` / `interval`:
   ```sql
   SELECT job, schema_user, last_date, next_date, interval, broken, what
   FROM   dba_jobs ORDER BY schema_user, job;
   ```
2. [ ] Translate the old `interval` (a date expression like `SYSDATE+1`) into a calendaring
       `repeat_interval` (e.g. `FREQ=DAILY`). Document the mapping.

### Approval gate
```bash
require_approval_token jobs dbmsjob-migrate \
  ".claude/skills/oracle-dba/job-scheduling-automation/references/runbooks.md#dbmsjob-migrate" "$ODB_APPROVAL_TOKEN"
```

### Procedure
**Option A - assisted (19c)**: `DBMS_SCHEDULER.CREATE_JOBS` / the documented migration of a
`DBMS_JOB` via `DBMS_SCHEDULER.CREATE_JOB(job_name=>..., job_type=>'PLSQL_BLOCK',
job_action=> the old WHAT, ...)`. Recreate as a scheduler job, then remove the old one:
```sql
-- 1. Create the equivalent scheduler job (or use scripts/create_scheduler_job.sh --execute):
BEGIN
  DBMS_SCHEDULER.CREATE_JOB(
    job_name        => '<OWNER>.<NEW_JOB_NAME>',
    job_type        => 'PLSQL_BLOCK',
    job_action      => q'[<the WHAT text from DBA_JOBS, made a complete BEGIN..END; block>]',
    start_date      => SYSTIMESTAMP,
    repeat_interval => '<translated calendaring string>',
    enabled         => TRUE);
END;
/
-- 2. Validate the new job runs correctly (RUN_JOB in non-prod / observe one cycle).
-- 3. Remove the legacy job:
EXEC DBMS_JOB.REMOVE(<old_job_number>);
COMMIT;
```
> 23ai: `DBMS_JOB` is desupported - perform this migration on 19c BEFORE upgrading, or
> immediately on first connect to 23ai using the captured `DBA_JOBS` definitions you saved
> while still on 19c (since `DBA_JOBS`/`DBMS_JOB` may be unavailable post-upgrade).

### Verification
```sql
SELECT owner, job_name, enabled, state FROM dba_scheduler_jobs
WHERE  owner = UPPER('<OWNER>') AND job_name = UPPER('<NEW_JOB_NAME>');
SELECT COUNT(*) FROM dba_jobs WHERE job = <old_job_number>;   -- expect 0 after REMOVE
```

### Rollback / abort
- Before removing the legacy job: drop the new scheduler job ([`#job-drop`](#job-drop)).
- After removing it: recreate the legacy job with `DBMS_JOB.SUBMIT` (19c only) from the
  saved `what`/`interval`, or keep using the new scheduler job (the intended end state).

---

## Appendix - quick diagnostic queries (read-only, safe to run any time)

```sql
-- Broken / failing jobs at a glance:
SELECT owner, job_name, state, enabled, failure_count
FROM   dba_scheduler_jobs WHERE state='BROKEN' OR failure_count>0
ORDER  BY failure_count DESC;

-- Recent failures with error code:
SELECT owner, job_name, log_date, status, error#
FROM   dba_scheduler_job_run_details
WHERE  status IN ('FAILED','ERROR','STOPPED') AND log_date > SYSTIMESTAMP - INTERVAL '1' DAY
ORDER  BY log_date DESC;

-- What is running right now:
SELECT owner, job_name, session_id, elapsed_time FROM dba_scheduler_running_jobs;
SELECT job_name, chain_name, step_name, state FROM dba_scheduler_running_chains;
```
Prefer the skill's read-only scripts (`scripts/checks/check_scheduler_jobs.sh`,
`scripts/job_failure.sh diagnose`, `scripts/configure_chain.sh status`) which add metrics
and structured logging around these queries.

---

**Remember:** nothing in this file self-executes. Print the section, complete pre-flight,
get the approval token, run by hand, verify, log. When in doubt, runbook.
