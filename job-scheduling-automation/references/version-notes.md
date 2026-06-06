# Job Scheduling & Automation - version notes (19c vs 23ai)

Scope of this file: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)**
Enterprise Edition that matter to the job-scheduling-automation skill - DBMS_SCHEDULER
jobs / programs / schedules / job classes / windows / chains, scheduler credentials,
external (OS) jobs, the `*_SCHEDULER_*` data-dictionary views, and the host OS
scheduler (cron / Windows Task Scheduler) used to drive the wrapper scripts.

All SQL / PL-SQL in `sql/*.sql` and all `scripts/*.{sh,ps1}` are written to run on
BOTH releases; where behaviour differs the wrapper branches or the operator follows
the per-version note below. Per `_common/references/conventions.md` section 11,
record any new per-version branch here.

## At-a-glance summary

- **DBMS_SCHEDULER is version-neutral for everything this skill does.** `CREATE_JOB`,
  `CREATE_PROGRAM`, `SET_ATTRIBUTE`, `ENABLE`/`DISABLE`, `CREATE_CHAIN`,
  `DEFINE_CHAIN_STEP`/`DEFINE_CHAIN_RULE`, calendaring `repeat_interval` syntax
  (`FREQ=...;BYHOUR=...`), and the `DBA_SCHEDULER_*` views are identical on 19c and
  23ai. No version branching is needed in the create/reschedule/chain/remediate family.
- **External jobs still require a scheduler CREDENTIAL on both releases.** The
  run-as-oracle-software-owner fallback is deprecated; this skill refuses a
  blank/placeholder credential on both. No OS password is ever embedded.
- **non-CDB is desupported in 23ai.** This skill never assumes non-CDB; jobs are
  created in whatever container `dba_ai_conn` selects. In multitenant, scheduler
  objects are per-container (CDB root vs PDB) on both releases.
- **23ai adds SQL-language scheduling conveniences** (e.g. `CREATE ... SCHEDULE`
  SQL DDL and broader read-only/standby scheduling controls) but the PL/SQL
  `DBMS_SCHEDULER` API this skill uses is unchanged and remains the portable choice.
- **The host OS scheduler (cron / Task Scheduler) is OS-version, not DB-version,
  dependent** - identical regardless of 19c vs 23ai.

## DBMS_SCHEDULER API & objects

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_SCHEDULER.CREATE_JOB` (job_type=PLSQL_BLOCK / STORED_PROCEDURE / EXECUTABLE / CHAIN) | Supported | Supported | Same `create_scheduler_job.sql` / `create_external_job.sql`; no branch. |
| `SET_ATTRIBUTE` for `max_failures`, `restartable`, `logging_level`, `repeat_interval`, `credential_name`, `number_of_arguments` | Supported | Supported | Conservative defaults set identically on both. |
| Calendaring `repeat_interval` (`FREQ`, `BYHOUR`, `BYDAY`, `INTERVAL`, `INCLUDE/EXCLUDE`) | Supported | Supported (same grammar; minor additions are backward-compatible) | `--interval` string passes through unchanged; validated for single-line + no quote injection. |
| `ENABLE` / `DISABLE` clears/sets the BROKEN flag and resumes/pauses scheduling | Supported | Supported | `job_failure_remediate.sql` re-ENABLE semantics identical. |
| Job chains: `CREATE_CHAIN`, `DEFINE_CHAIN_STEP`, `DEFINE_CHAIN_RULE`, `ENABLE` | Supported (Database Scheduler, EE) | Supported | Same `configure_chain.sql` 2-step template; no branch. Chains need the (built-in) rules/AQ infrastructure present on both. |
| `DROP_JOB` / `DROP_CHAIN` / `DROP_PROGRAM` / `RUN_JOB(force)` | Supported | Supported | TIER 3 on BOTH; never in a T2 script - runbook-only (`#job-drop`, `#chain-drop`, `#force-run`). |
| `auto_drop` for one-off jobs | Supported | Supported | `--auto-drop` passes through; default FALSE for recurring jobs. |

## Scheduler credentials & external jobs

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_CREDENTIAL.CREATE_CREDENTIAL` + `DBA_SCHEDULER_CREDENTIALS` view | Supported (legacy `DBMS_SCHEDULER.CREATE_CREDENTIAL` deprecated since 12c) | Supported | Skill never creates a credential; it REQUIRES a pre-existing one (created out of band from the wallet) and verifies it via `DBA_SCHEDULER_CREDENTIALS`. |
| External job runs the OS program as the credential's OS user | Required for security | Required (run-as-software-owner deprecated) | A blank/placeholder credential is refused (`EX_SECRET`); no OS password is ever embedded on either release. |
| `job_type=EXECUTABLE` + `SET_JOB_ARGUMENT_VALUE` positional argv | Supported | Supported | Same arg-parsing loop in `create_external_job.sql`. |

## Data-dictionary views (monitoring / diagnostics)

| View used | 19c | 23ai | Note |
|-----------|-----|------|------|
| `DBA_SCHEDULER_JOBS` (enabled, state, failure_count, run_count, next_run_date, max_failures, restartable) | Present | Present | Same columns; `scheduler_job_status.sql` / `job_failure_diagnose.sql` need no branch. |
| `DBA_SCHEDULER_RUNNING_JOBS` (session_id, elapsed_time, cpu_used) | Present | Present | Same. |
| `DBA_SCHEDULER_JOB_RUN_DETAILS` (status, error#, additional_info, run_duration, actual_start_date, log_date) | Present | Present | Error-stack triage identical. |
| `DBA_SCHEDULER_JOB_LOG` (operation, status - RUN/RETRY/STOP/recovery) | Present | Present | Same. |
| `DBA_SCHEDULER_PROGRAMS` | Present | Present | Disabled-program scan identical. |
| `DBA_SCHEDULER_CHAINS` / `_CHAIN_STEPS` / `_CHAIN_RULES` / `DBA_SCHEDULER_RUNNING_CHAINS` | Present | Present | `chain_status.sql` columns (number_of_steps, rule_set_name, inner_chain_name, event_schedule_name, state, error#) present on both. |
| `DBA_SCHEDULER_CREDENTIALS` | Present | Present | Credential precheck identical. |
| `FETCH FIRST n ROWS ONLY` row-limit syntax | Supported (12c+) | Supported | Used throughout; no ROWNUM fallback needed. |
| `STATUS IN ('FAILED','ERROR','STOPPED')` run-detail values | Same set | Same set | Failed-run counting regex identical. |

## 23ai additions (informational - this skill stays on the portable API)

- **`CREATE/ALTER/DROP SCHEDULE` and related SQL DDL** broaden how schedules can be
  defined in 23ai, and read-only / standby-aware scheduling controls are richer.
  This skill deliberately uses the **`DBMS_SCHEDULER` PL/SQL API** for create/modify
  so a single code path runs on both releases. If a site adopts 23ai SQL-DDL
  scheduling, document the equivalent in `references/runbooks.md` rather than
  branching the wrappers.
- **SQL Transaction / lightweight job features** in 23ai do not change the heavyweight
  job lifecycle this skill manages.

## Deprecations / desupport relevant to job scheduling (19c -> 23ai)

- **non-CDB architecture: desupported in 23ai.** Jobs target the container
  `dba_ai_conn` selects; scheduler objects are per-container on both. No script
  assumes non-CDB.
- **`DBMS_JOB` (legacy job API): long deprecated; removed in favour of
  DBMS_SCHEDULER.** This skill uses **DBMS_SCHEDULER only** - never `DBMS_JOB`. If a
  legacy `DBMS_JOB` job is found during monitoring, migrating it to DBMS_SCHEDULER
  is an operator task (note it in the runbook); 23ai no longer supports `DBMS_JOB`.
- **Legacy `DBMS_SCHEDULER.CREATE_CREDENTIAL`: deprecated since 12c; use
  `DBMS_CREDENTIAL.CREATE_CREDENTIAL`.** Credential creation is out of band; this
  skill only consumes an existing credential.
- No deprecated `V$` / `DBA_*` views or removed parameters from the 19c->23ai jump
  are used by this skill; all queried objects are present and behave identically on
  both releases.

## OS scheduler (cron / Windows Task Scheduler)

- The host scheduler that fires the wrapper scripts (`cron/crontab.d`,
  `cron/task-scheduler.xml`) is **OS-dependent, not DB-version-dependent** - the
  same drop-ins work whether the target is 19c or 23ai.
- `check_cron_jobs.{sh,ps1}` inspect the host scheduler and the oracle-dba
  structured logs and require NO database connection, so they function across both
  releases and even when the DB is down.

## General

- All `DBA_*` objects and `FETCH FIRST n ROWS ONLY` row-limiting used here are
  present and behave identically on both releases.
- Calendaring strings, chain rule conditions/actions, and credential semantics are
  unchanged 19c -> 23ai.
- Any future per-version branch should be added to the relevant wrapper/SQL and
  noted here, per `_common/references/conventions.md` section 11.
