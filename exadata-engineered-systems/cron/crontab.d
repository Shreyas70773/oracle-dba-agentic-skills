# =============================================================================
# Oracle DBA - Exadata / Engineered Systems : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here patches a cell/switch/compute node, rebuilds a griddisk, sets a cell
# IORMPLAN, resizes flash cache, or rebalances for an expansion - all of that is
# TIER 3, lives in references/runbooks.md, and is human-driven (require_approval_token).
# Never schedule a T3 action.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this file
#     to /etc/cron.d/oracle-dba-exadata (system crontab: includes the user field shown)
#     or paste the lines (minus the user field) into `crontab -e` for the oracle account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved
#     connection `dba_ai_conn` is in scope, and whose key-based SSH can reach the cells
#     (for cellcli/dcli) and run exachk/ahfctl. Secrets come from the wallet only.
#   - T2 jobs require --execute (dry-run is the default); drop --execute for a safe
#     preview-only run. The patch precheck below is intentionally PREVIEW (no --execute)
#     so cron never even runs patchmgr; flip per change window by hand.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e`)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/exadata-engineered-systems
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Weekly Exadata health check: exachk/AHF + in-DB summary (T1, read-only) -
# Exadata best practice is a regular exachk. Read-only; produces a timestamped
# report and surfaces findings. Add --skip-indb to run host-only.
0 2 * * 0  oracle  $ODB_HOME/scripts/run_exachk.sh --silent >> /var/log/oracle-dba/exadata/cron_exachk.out 2>&1

# --- Daily storage-cell status: cellcli/dcli LIST verbs (T1, read-only) ------
# Surfaces non-NORMAL griddisks/celldisks/physicaldisks and unexamined critical
# cell alerts every morning. No mutation. Off-cluster it no-ops cleanly.
30 6 * * *  oracle  $ODB_HOME/scripts/cell_status.sh >> /var/log/oracle-dba/exadata/cron_cell_status.out 2>&1

# --- Daily IORM visibility: cell IORMPLAN + in-DB DBRM plan (T1, read-only) ---
# Confirms the active IORM/DBRM picture across cells and the DB.
45 6 * * *  oracle  $ODB_HOME/scripts/iorm_status.sh >> /var/log/oracle-dba/exadata/cron_iorm.out 2>&1

# --- Daily Smart Scan / flash cache diagnostics (T1, read-only, in-DB) -------
# "Am I getting Smart Scan / flash benefit?" trend. sqlcl-mcp via dba_ai_conn.
50 6 * * *  oracle  $ODB_HOME/scripts/run_exachk.sh --skip-indb --silent >/dev/null 2>&1 ; sql -S -L -name dba_ai_conn @$ODB_HOME/sql/smartscan_diagnostics.sql >> /var/log/oracle-dba/exadata/cron_smartscan.out 2>&1

# --- Weekly expansion / capacity readiness (T1, read-only, in-DB) ------------
# Per-disk-group headroom, balance/skew, rebalance-in-flight, ASM power limit -
# the facts a human needs before a rack scale-out (the scale-out itself is T3).
15 7 * * 1  oracle  sql -S -L -name dba_ai_conn @$ODB_HOME/sql/expansion_readiness.sql >> /var/log/oracle-dba/exadata/cron_expansion.out 2>&1

# --- Monthly patch-readiness PREVIEW for storage cells (T2, PREVIEW ONLY) -----
# Prints the exact patchmgr precheck command WITHOUT running it (no --execute).
# This NEVER applies a patch. Run the actual precheck/apply by hand per change
# window: scripts/patch_precheck.sh --component cells --patch-dir <DIR> --execute,
# then references/runbooks.md#exadata-patching for the (T3) apply.
0 8 1 * *  oracle  $ODB_HOME/scripts/patch_precheck.sh --component cells >> /var/log/oracle-dba/exadata/cron_patch_precheck.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): cell/switch/compute patch APPLY,
# griddisk/celldisk/flashcache create/alter/drop, cell IORMPLAN config, DBRM plan
# DEFINITION DDL, ASM rebalance for expansion. See references/runbooks.md.
# The reversible T2 actions (dbrm_plan_apply --execute, flashcache_hint --execute,
# patch_precheck --execute) are deliberately left to be run by hand under a change
# ticket, not scheduled, because they are change-window operations.
# =============================================================================
