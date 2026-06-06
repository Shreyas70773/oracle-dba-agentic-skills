# =============================================================================
# Oracle DBA - Performance Tuning & Diagnostics : Linux cron (drop-in /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only) and T2 (reversible, dry-run-default) jobs
# ONLY. NOTHING here changes an execution plan, an optimizer/instance parameter,
# memory sizing, or object structure - all of that is TIER 3, lives in
# references/runbooks.md, and is human-driven (require_approval_token). Killing a
# session is operator-decided (needs a specific SID/SERIAL#) and is intentionally
# NOT scheduled here.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this
#     file to /etc/cron.d/oracle-dba-performance-tuning (system crontab: includes
#     the user field shown) or paste the lines (minus the user field) into
#     `crontab -e` for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope.
#   - T2 jobs require --execute (dry-run is the default); drop --execute to turn
#     any line into a safe preview-only run.
#   - Secrets come from the wallet only - never put credentials in this file.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/performance-tuning-diagnostics
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Performance triage snapshot every 15 min (T1, read-only) ----------------
# First-response "is the DB slow / blocked / hot" snapshot. Surfaces blockers,
# high host CPU, and tablespace pressure as findings in the log; never acts.
# Tune thresholds to taste.
*/15 * * * *  oracle  $ODB_HOME/scripts/checks/perf_triage.sh --max-tbs-pct 90 --block-warn-secs 30 >> /var/log/oracle-dba/performance-tuning/cron_triage.out 2>&1

# --- Hourly blocking/runaway session finder (T1, read-only) ------------------
# Read-only via SQLcl saved connection; lists blocking-lock chains + long-running
# sessions so an operator can DECIDE whether to kill one (kill_session is T2,
# operator-run, NOT scheduled). Diagnostics-Pack-free (uses V$ only).
0 * * * *  oracle  sql -S -L -name dba_ai_conn @$ODB_HOME/sql/blockers.sql >> /var/log/oracle-dba/performance-tuning/cron_blockers.out 2>&1

# --- Hourly top-SQL / resource-consumer ranking (T1, read-only) --------------
# Surfaces the heaviest SQL + sessions + waits to feed the SQL-tuning runbook.
# V$-based; no Diagnostics Pack required.
5 * * * *  oracle  sql -S -L -name dba_ai_conn @$ODB_HOME/sql/top_sql.sql >> /var/log/oracle-dba/performance-tuning/cron_top_sql.out 2>&1

# --- Daily wait-event / time-model report (T1, read-only) --------------------
# Where DB time goes over the last hour; trend the dominant wait class.
20 7 * * *  oracle  $ODB_HOME/scripts/perf_diag.sh waits --minutes 60 --top-n 15 >> /var/log/oracle-dba/performance-tuning/cron_waits.out 2>&1

# --- Daily parallel-execution health report (T1, read-only) ------------------
# PX parameters + downgrade rate; watch for chronic downgrades.
25 7 * * *  oracle  $ODB_HOME/scripts/perf_diag.sh parallel >> /var/log/oracle-dba/performance-tuning/cron_parallel.out 2>&1

# --- Monthly fixed-object + dictionary statistics gather (T2) ----------------
# Gather X$/SYS stats on a representative load; NOT nightly (stats over fixed
# objects are stable). --execute required; drop it to preview only.
0 2 1 * *  oracle  $ODB_HOME/scripts/gather_fixed_dict_stats.sh --kind BOTH --execute >> /var/log/oracle-dba/performance-tuning/cron_fixed_dict_stats.out 2>&1

# --- (OPTIONAL, T2) Weekly manual schema stats refresh -----------------------
# The auto optimizer stats autotask normally covers this; enable ONLY for a
# schema the autotask is intentionally not covering. Edit --owner. --execute req.
# 0 3 * * 0  oracle  $ODB_HOME/scripts/gather_stats.sh --scope SCHEMA --owner SALES --execute >> /var/log/oracle-dba/performance-tuning/cron_gather_stats.out 2>&1

# =============================================================================
# NOT scheduled (operator-decided or TIER 3, human-driven only):
#   - kill_session            (T2; needs a specific SID/SERIAL# decision)
#   - baseline_manage         (T2; pin/unpin a specific plan on demand)
#   - sql_tuning_advisor run  (T2; run for a specific sql_id on demand)
#   - spa_run                 (T2; SQL-tuning-set trial on demand)
#   - autotask_stats_set      (T2; change the autotask state on demand, not on a timer)
#   - AWR/ADDM/ASH reports    (T1; generated on demand for a chosen snapshot window)
#   - ALL T3 remediation: apply profile/index/baseline, baseline DROP, wait/latch/
#     memory/optimizer-param/histogram/parallel changes, Database Replay,
#     partitioning DDL  -> references/runbooks.md (require_approval_token).
# =============================================================================
