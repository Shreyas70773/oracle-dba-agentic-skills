# Performance Tuning & Diagnostics - version notes (19c vs 23ai)

Scope: behavioural deltas between Oracle **19c (19.x)** and **23ai (23.x)** Enterprise
Edition that matter to this skill — triage, optimizer statistics, AWR/ADDM/ASH,
top-SQL / blockers, kill-session, SQL plan baselines (SPM), SQL Tuning Advisor, SPA,
execution-plan / index / wait / latch / memory / optimizer-param / histogram / parallel
analysis, real-time SQL monitoring, Database Replay, and partitioning. Every SQL/PLSQL
file here is written to run on **BOTH** releases; where a construct differs the wrapper
either branches or the per-version note below tells the operator what to use. Per
`_common/references/conventions.md` section 11, record any new per-version branch here.

## At-a-glance summary

- **Diagnostic SQL is version-neutral.** Every `V$/GV$/DBA_/DBA_HIST_` view, every
  `DBMS_XPLAN`, `DBMS_SQLTUNE`/`DBMS_SQL_MONITOR`, `DBMS_STATS`, `DBMS_SPM`,
  `DBMS_ADDM`, `DBMS_WORKLOAD_REPOSITORY`, `DBMS_SQLPA`, `DBMS_WORKLOAD_CAPTURE/REPLAY`
  call used in this skill exists on 19c and 23ai. No branch is needed in the read-only
  report family.
- **`FETCH FIRST n ROWS ONLY`** row-limiting is used throughout and is supported on both
  (12c+); no `ROWNUM` fallback is required.
- **non-CDB is desupported in 23ai.** No script assumes non-CDB; all work targets the
  container `dba_ai_conn` selects. AWR/ASH at PDB granularity behaves the same on both.
- **Licensing rules are unchanged.** Diagnostics Pack (AWR/ADDM/ASH, Real-Time SQL
  Monitoring), Tuning Pack (SQL Tuning Advisor, SPA), Real Application Testing
  (Database Replay) apply identically on 19c and 23ai. The wrappers' attestation gates
  are version-independent.
- **The big 23ai delta is automation defaults, not syntax**: real-time statistics and
  high-frequency automatic stats become generally usable, Automatic SQL Plan Management
  and the automatic indexing / SQL tuning autotasks evolve, and the optimizer's
  default feature level moves. The *commands* this skill issues are the same; the
  *baseline behaviour you are diagnosing* may differ.

## Optimizer statistics (gather / autotask / fixed+dict / histogram)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_STATS.GATHER_*_STATS` API (schema/table/dictionary/fixed) | Supported | Supported | Same `gather_stats.sql` / `gather_fixed_dict_stats.sql`; no branch. |
| Stats history + `DBMS_STATS.RESTORE_*_STATS`, `DBA_TAB_STATS_HISTORY` | Supported | Supported | Rollback path in `#optimizer-param-tuning` is identical on both. |
| Auto optimizer stats autotask client (`auto optimizer stats collection`) via `DBMS_AUTO_TASK_ADMIN` | Supported | Supported | `autotask_stats_set.sql` toggles the same client name on both. |
| **Real-time statistics** (online stats maintained during conventional DML) | EE/Exadata feature, conventional-path; present 19c | Present, broader applicability | Diagnostic only here; if `NOTES=STATS_ON_CONVENTIONAL_DML` appears in plan stats, that is expected on both — do not "correct" it. |
| **High-frequency automatic stats** (`DBMS_STATS.SET_GLOBAL_PREFS('AUTO_TASK_*')`) | Available | Available, more commonly enabled by default tooling | Note when diagnosing "stats suddenly fresh" — autotask may be high-frequency in 23ai. |
| `METHOD_OPT` / histogram creation (`FOR COLUMNS SIZE AUTO|1|n`) | Supported | Supported | Same DDL in `#histogram-skew`; bucket semantics unchanged. |
| `DBA_TAB_COL_STATISTICS` / `DBA_TAB_HISTOGRAMS` (skew analysis) | Present | Present | `histogram_skew_analysis.sql` identical. |

## SQL plan management (SPM) & SQL Tuning Advisor / profiles

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_SPM` LOAD_PLANS_FROM_CURSOR_CACHE / FROM_AWR, ALTER_SQL_PLAN_BASELINE, DROP, CREATE/PACK/UNPACK_STGTAB | Supported | Supported | `baseline_manage.sql` (T2) + `#baseline-drop` (T3) unchanged. |
| `DBA_SQL_PLAN_BASELINES` columns (enabled/accepted/fixed/origin) | Present | Present | Same audit (`baseline_list.sql`). |
| **Automatic SQL Plan Management** evolve autotask | Present (`SYS_AUTO_SPM_EVOLVE_TASK`) | Present; auto-capture/auto-evolve behaviour tuned | Diagnostic awareness only; this skill never relies on auto-evolve to make a change. |
| `DBMS_SQLTUNE` (Tuning Advisor: CREATE/EXECUTE/REPORT_TUNING_TASK, ACCEPT/ALTER/DROP_SQL_PROFILE) | Supported | Supported | `sql_tuning_advisor_run.sql` / `_review.sql` + `#sql-tuning-advisor` unchanged. `DBMS_AUTO_SQLTUNE` for the autotask present on both. |
| `DBA_SQL_PROFILES` (`force_matching`, `status`) | Present | Present | Same verification in `#sql-tuning-advisor`. |
| `DBA_ADVISOR_TASKS / _ACTIONS / _RECOMMENDATIONS` | Present | Present | Advisor review + apply queries identical. |

## Execution plan, real-time SQL monitoring & SQL Performance Analyzer

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_XPLAN.DISPLAY_CURSOR(... 'ALLSTATS LAST')` (A-Rows vs E-Rows) | Supported | Supported | `sql_plan_analysis.sql` identical; needs `STATISTICS_LEVEL=ALL` or `GATHER_PLAN_STATISTICS` for actuals on both. |
| `V$SQL`, `V$SQLSTATS`, `V$SQL_PLAN`, `V$SQL_MONITOR`, `V$SQL_PLAN_MONITOR` | Present | Present | `top_sql.sql` / `sqlmon_report.sql` unchanged. |
| SQL Monitor reporting API | `DBMS_SQLTUNE.REPORT_SQL_MONITOR` (works 19c) and `DBMS_SQL_MONITOR.REPORT_SQL_MONITOR` (12.2+) | Both present; `DBMS_SQL_MONITOR` is the forward package | `sqlmon_report.sql` / `#realtime-sqlmon` show both forms; either works on both. |
| `DBMS_SQLPA` (SQL Performance Analyzer) + SQL Tuning Sets (`DBMS_SQLTUNE.*_SQLSET`) | Supported | Supported | `spa_run.sql` (`EXECUTE_ANALYSIS_TASK` EXPLAIN vs TEST EXECUTE) identical; RAT/Tuning Pack. |
| `optimizer_features_enable` default | `19.1.0` | `23.x` (e.g. `23.1.0`) | A 23ai plan can differ from 19c purely from OFE. `#optimizer-param-tuning` shows pinning OFE for a controlled probe; choose the value matching the *release you are on*. |

## Index, wait, latch, memory & parallel analysis

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| Index usage tracking | **`DBA_INDEX_USAGE`** + `V$INDEX_USAGE_INFO` (12.2+); legacy `ALTER INDEX ... MONITORING USAGE` / `V$OBJECT_USAGE` is deprecated | Same modern view set (legacy fully superseded) | `index_analysis.sql` / `#index-strategy` use `DBA_INDEX_USAGE`; never the deprecated `V$OBJECT_USAGE`. |
| **Automatic Indexing** (`DBMS_AUTO_INDEX`) | Exadata/EE; off by default | Present; more broadly applicable | Diagnostic awareness only; auto-created indexes (`SYS_AI%`) may appear — note them, do not blindly drop. Manual index DDL stays T3 (`#index-strategy`). |
| `ALTER INDEX ... REBUILD ONLINE`, `CREATE INDEX ... INVISIBLE ONLINE`, `optimizer_use_invisible_indexes` | Supported | Supported | `#index-strategy` DDL identical. |
| `V$SYSTEM_EVENT`, `V$SESSION` (`wait_class`,`state`), `V$ACTIVE_SESSION_HISTORY`, `V$SYS_TIME_MODEL` | Present | Present | `wait_event_analysis.sql` / `#wait-event` unchanged. |
| `V$LATCH`, `V$LATCH_CHILDREN`, `V$MUTEX_SLEEP`, `V$MUTEX_SLEEP_HISTORY` | Present | Present | `latch_mutex_analysis.sql` / `#latch-mutex` unchanged. |
| Memory advisories `V$SGA_TARGET_ADVICE`, `V$PGA_TARGET_ADVICE`, `V$MEMORY_TARGET_ADVICE`, `V$SGA_DYNAMIC_COMPONENTS`, `V$PGASTAT` | Present | Present | `memory_advisor.sql` / `#memory-tuning` unchanged; same `ALTER SYSTEM` SGA/PGA params. |
| PX views/params `V$PX_PROCESS_SYSSTAT`, `parallel_degree_policy`, `parallel_servers_target`, `parallel_max_servers`, `cpu_count` | Present | Present | `parallel_exec_analysis.sql` / `#parallel-exec-tuning` unchanged. |
| **Parallel "downgraded" statistic names** in `V$SYSSTAT` | `Parallel operations downgraded ...` family | Same statistic-name family | The downgrade query uses a `LIKE 'Parallel operations%downgraded%'` match so it works on both without hardcoding an exact name. |

## Database Replay (Real Application Testing)

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_WORKLOAD_CAPTURE` / `DBMS_WORKLOAD_REPLAY` (START/FINISH_CAPTURE, PROCESS/INITIALIZE/PREPARE/START_REPLAY, REPORT) | Supported | Supported | `#database-replay` runbook identical; capture on prod, replay only on a restored TEST target. |
| `DBA_WORKLOAD_CAPTURES` / `DBA_WORKLOAD_REPLAYS` status views | Present | Present | Same status/verification queries. |
| `wrc` replay client (OS) | Present | Present | Same OS step; connect via wallet, never plaintext. |

## Partitioning

| Aspect | 19c | 23ai | Handling in this skill |
|--------|-----|------|------------------------|
| `DBMS_REDEFINITION` online convert heap -> partitioned (CAN_REDEF/START/COPY_TABLE_DEPENDENTS/SYNC/FINISH/ABORT) | Supported | Supported | `#partitioning` online-redef flow identical on both. |
| `ALTER TABLE ... MODIFY ... PARTITION BY ... ONLINE` (one-step online conversion of an existing table) | Supported (18c+) | Supported, refined | `#partitioning` shows it as the 23ai-friendly alternative to redefinition; both releases accept it (use redefinition where the one-step path is not applicable). |
| `SPLIT`/`MERGE`/`ADD`/`DROP PARTITION ... ONLINE`, `UPDATE INDEXES`, local vs global index maintenance | Supported | Supported | `#partitioning` maintenance DDL identical; `DROP PARTITION` removes data on both (back up first). |
| `DBA_PART_TABLES`, `DBA_TAB_PARTITIONS`, `DBA_SEGMENTS` | Present | Present | `partition_analysis.sql` unchanged. |

## Deprecations / desupport relevant to this skill (19c -> 23ai)

- **`V$OBJECT_USAGE` / `ALTER INDEX ... MONITORING USAGE`** (legacy index-usage tracking)
  is deprecated; this skill uses `DBA_INDEX_USAGE` + `V$INDEX_USAGE_INFO` on both.
- **non-CDB architecture: desupported in 23ai.** All work targets the connected
  container; no script assumes non-CDB.
- **No removed parameters or dropped `V$`/`DBA_*` views** from the 19c->23ai jump are
  used by this skill; everything queried is present on both releases.
- Be aware (diagnostic context, not a command change): 23ai changes default
  *automation* behaviour — real-time/high-frequency stats, Automatic SQL Plan
  Management, automatic indexing, and a newer `optimizer_features_enable` default. When
  a plan or stat differs between releases for the same SQL, suspect these defaults
  before changing anything; remediation still flows through the T3 runbooks.

## General

- All `V$/GV$/DBA_/DBA_HIST_` objects, `DBMS_*` packages, and SQL syntax used here are
  present and behave identically on 19c and 23ai EE for the purposes of this skill.
- Any future per-version branch must be added to the relevant wrapper/SQL and noted
  here, per `_common/references/conventions.md` section 11.
