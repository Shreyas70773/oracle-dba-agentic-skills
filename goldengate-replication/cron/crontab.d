# /etc/cron.d-style drop-in for oracle-dba goldengate-replication (Linux)
# ---------------------------------------------------------------------------
# Only TIER-1 OBSERVE jobs (read-only, safe to self-execute on a schedule) are
# enabled by default. They change nothing; severity travels in metrics/log lines.
# T2 jobs default to dry-run and require explicit --execute, so they are NOT
# scheduled to fire automatically; one OPTIONAL T2 example (trail purge) is left
# commented for an operator who has reviewed the retention policy. T3 is never
# scheduled (runbook-only + approval token).
#
# Adjust SCHK_HOME / OGG_HOME and flags to your environment. Output goes to the
# canonical log path via the scripts' own logging; cron stdout/err is discarded.
# Format: m h dom mon dow user command

SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin
OGG_HOME=/u01/app/ogg
SCHK_HOME=/opt/.claude/skills/oracle-dba/goldengate-replication/scripts

# --- T1 OBSERVE: process status (Extract/Replicat/path) every 5 min ---
*/5 * * * * oracle $SCHK_HOME/process_monitor.sh >/dev/null 2>&1

# --- T1 OBSERVE: end-to-end replication lag every 5 min (warn 60s / crit 300s) ---
*/5 * * * * oracle $SCHK_HOME/lag_monitor.sh --warn 60 --crit 300 >/dev/null 2>&1

# --- T1 OBSERVE: heartbeat freshness every 5 min (stale > 120s = warn/crit) ---
*/5 * * * * oracle $SCHK_HOME/heartbeat_monitor.sh --stale 120 >/dev/null 2>&1

# --- T1 OBSERVE: logical-replication triage bundle, hourly (read-only) ---
17 * * * * oracle $SCHK_HOME/logical_repl_healthcheck.sh >/dev/null 2>&1

# --- T2 REVERSIBLE (OPTIONAL, disabled by default): nightly trail purge ---
# Dry-run is the default; the line below uses --execute, so it is COMMENTED OUT.
# Enable ONLY after an operator has set --trail-dir/--prefix and confirmed the
# retention policy. Supply --min-seq from `INFO ... DETAIL` to purge by sequence
# (without it the script falls back to age-only with a doubled safety margin).
# 30 2 * * * oracle $SCHK_HOME/trail_management.sh --trail-dir /u01/ogg/dirdat --prefix ec --retention-hours 168 --execute >/dev/null 2>&1
#
# NOTE: SQL-only T1 checks (supplemental_log_check / cdr_status / mview_status /
# initial_load_readiness / process_status / replication_lag / heartbeat_status)
# are run via SQLcl MCP through dba_ai_conn, not host cron. mview_refresh and
# initial_load_config are operator-invoked T2 (intent-gated), not scheduled.
