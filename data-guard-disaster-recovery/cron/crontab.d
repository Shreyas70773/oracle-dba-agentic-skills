# oracle-dba / data-guard-disaster-recovery — Linux cron fragment (crontab.d style)
# Install: copy/symlink into /etc/cron.d/  (these lines include the run-as user
# column, as /etc/cron.d/ requires). Owned by root:root, mode 0644.
#
# ────────────────────────────────────────────────────────────────────────────
# WHAT IS SCHEDULED, AND WHY ONLY THESE
# Only TIER-1 (OBSERVE, read-only) Data Guard jobs are scheduled. They change
# nothing, are safely re-runnable, and log to the canonical path
#   /var/log/oracle-dba/data-guard/data-guard.log
# so a monitor/alerting pipeline can scrape the KEYVAL/metric lines for apply
# lag, transport lag, and archive-gap counts.
#
# NOTHING T2+ IS SCHEDULED — BY DESIGN. The T2 actions in this skill
#   (archive_gap_resolution nudge, dg_broker_config set/enable,
#    dg_observer start/stop, active_data_guard enable/disable)
# default to --dry-run and require an explicit, human-intended --execute. They
# are reversible but are NOT fire-and-forget: a gap nudge restarts Redo Apply, an
# ADG toggle changes open_mode, the observer underpins automatic failover. These
# are operator-driven, not cron-driven. (One exception worth noting: an FSFO
# observer is a long-running daemon — run it under systemd/a service on the
# observer host, NOT a cron entry. See references/runbooks.md#fsfo.)
#
# ALL TIER-3 work (setup, switchover/failover, reinstate, build/rebuild, FSFO
# enable, snapshot/cascaded conversion) is runbook-only + approval token and is
# NEVER scheduled.
#
# Adjust ORACLE_HOME/SID, the dba_ai_conn wallet env, and the absolute skill path
# below to the target host before installing. dgmgrl SHOW (the `broker`/`all`
# subcommands) is read-only and safe to schedule where the broker is in use.
# ────────────────────────────────────────────────────────────────────────────

SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin
# Absolute path to this skill on the target host (edit to match the deployment):
DG_SKILL=/opt/oracle-dba/.claude/skills/oracle-dba/data-guard-disaster-recovery

# Every 5 min — full DG health snapshot (in-DB report + broker SHOW CONFIGURATION).
# Catches role/open_mode/protection drift and broker warnings early.
*/5 * * * *  oracle  "$DG_SKILL/scripts/dg_status.sh" all >/dev/null 2>&1

# Every 2 min — tight apply/transport lag (via dba_ai_conn). High-frequency so an
# RPO/RTO dashboard sees lag growth quickly. dg_lag_monitor.sql is read-only.
*/2 * * * *  oracle  ORACLE_SID="$ORACLE_SID" sql -S /nolog @"$DG_SKILL/sql/dg_lag_monitor.sql" >/dev/null 2>&1

# Every 5 min — archive/redo gap DETECT only (read-only). Emits archive_gap_count.
# This is the `detect` subcommand; it never nudges/recovers (that is the T2 path,
# operator-only).
*/5 * * * *  oracle  "$DG_SKILL/scripts/archive_gap_resolution.sh" detect >/dev/null 2>&1

# Hourly — readiness PASS/FAIL inventory (params, FORCE LOGGING, SRLs, TDE, flashback).
# Surfaces configuration drift that would block a future switchover/failover.
17 * * * *  oracle  ORACLE_SID="$ORACLE_SID" sql -S /nolog @"$DG_SKILL/sql/dg_config_check.sql" >/dev/null 2>&1
