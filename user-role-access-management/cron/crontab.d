# =============================================================================
# Oracle DBA - User, Role & Access Management : Linux cron (drop-in for /etc/cron.d/)
# =============================================================================
# Schedulable T1 (observe, read-only) and T2 (reversible, dry-run-default) jobs only.
# NOTHING here performs a T3 action - proxy-auth / CMU / EUS setup, DROP USER, and
# DBA-class grants are TIER 3, live in references/runbooks.md, and are human-driven
# (require_approval_token). Never schedule a T3 action.
#
# Most scheduled jobs here are READ-ONLY reviews (recertification evidence, expiry sweep,
# privilege/profile/directory inventories). A T2 line is shown WITHOUT --execute so it
# runs as a safe preview/audit by default; add --execute only after deliberate review.
#
# INSTALL
#   - Edit ODB_HOME below to your real skill install root, then either copy this file to
#     /etc/cron.d/oracle-dba-urac (system crontab: includes the user field shown) or paste
#     the lines (minus the user field) into `crontab -e` for the oracle service account.
#   - Run under a service account whose Oracle Wallet entry for the SQLcl saved connection
#     dba_ai_conn is in scope. On Data Guard, run reviews against the PRIMARY (LAST_LOGIN
#     is primary-side). Secrets come from the wallet only - never put credentials here.
#
# Cron field order:  m h dom mon dow  user  command
# (omit the `user` field if installing via `crontab -e` instead of /etc/cron.d/)
# =============================================================================

ODB_HOME=/opt/oracle-dba/.claude/skills/oracle-dba/user-role-access-management
SHELL=/bin/bash
PATH=/usr/local/bin:/usr/bin:/bin

# --- Daily expired / soon-to-expire account sweep (T1, read-only) ------------
# Surfaces EXPIRED and within-14-day-expiry accounts before business hours so the
# service desk can act. Remediation stays manual (T2 + --execute) by design.
0 6 * * *  oracle  $ODB_HOME/scripts/expired_accounts.sh report --days 14 >> /var/log/oracle-dba/user-role-access-management/cron_expired_report.out 2>&1

# --- Weekly access review / recertification evidence pack (T1, read-only) ----
# Account inventory, dormant (>90d) accounts, privileged role membership, ANY privileges,
# grantable object grants, proxy relationships, default-password accounts + KEYVAL metrics.
0 7 * * 1  oracle  $ODB_HOME/scripts/access_review.sh --dormant-days 90 >> /var/log/oracle-dba/user-role-access-management/cron_access_review.out 2>&1

# --- Weekly full privilege inventory (T1, read-only) -------------------------
# System/object/role grants for ALL grantees + sensitive-grant focus list. Feeds the
# recertification and least-privilege drift review.
30 7 * * 1  oracle  $ODB_HOME/scripts/grant_privilege.sh review >> /var/log/oracle-dba/user-role-access-management/cron_priv_review.out 2>&1

# --- Weekly profile inventory (T1, read-only) --------------------------------
# Password limits per profile + assigned-user counts; detect profile drift from policy.
45 7 * * 1  oracle  $ODB_HOME/scripts/profile_manage.sh list >> /var/log/oracle-dba/user-role-access-management/cron_profile_list.out 2>&1

# --- Weekly directory-integration / proxy review (T1, read-only) -------------
# Pre-flight/verification snapshot of proxy relationships + CMU/EUS global users/roles.
# Read-only companion to the T3 runbooks; flags unexpected proxy/global-mapping drift.
0 8 * * 1  oracle  $ODB_HOME/scripts/directory_integration_review.sh all >> /var/log/oracle-dba/user-role-access-management/cron_dir_review.out 2>&1

# --- (OPTIONAL, T2 audit) Password verify function drift check ---------------
# WITHOUT --execute this is a dry-run preview that reports whether the verify function
# would be (re)installed. Add --execute ONLY if you want the function refreshed on schedule.
# 15 8 * * 1  oracle  $ODB_HOME/scripts/password_policy.sh --func ODB_VERIFY_PASSWORD --min-length 12 >> /var/log/oracle-dba/user-role-access-management/cron_pwpolicy.out 2>&1

# =============================================================================
# NOT scheduled (TIER 3, human-driven only): proxy authentication setup, CMU / LDAP / AD
# integration, Enterprise User Security (EUS) setup, DROP USER, and DBA-class privileged
# grants. See references/runbooks.md (#proxy-auth, #cmu, #eus, #drop-user, #privileged-grant).
# Account create/lock/unlock/expire-remediate, schema/role create, standard grants,
# profiles, and the password verify function are T2: run them on demand with --execute
# under change control, not on an unattended schedule.
# =============================================================================
