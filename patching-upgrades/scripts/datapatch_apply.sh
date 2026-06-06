#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# datapatch_apply.sh - Run Oracle `datapatch -verbose` to reconcile the SQL registry
# with the patched binaries (the in-database "SQL half" of an RU / one-off / OJVM
# patch). Datapatch is a host BINARY (ORACLE_HOME/OPatch/datapatch) and CANNOT go
# through SQLcl MCP (restrict level 4 = no host commands), so it runs here as a
# script. The READ-ONLY VERIFICATION half (sql/datapatch_verify.sql) DOES go through
# SQLcl MCP on dba_ai_conn for the postcheck.
#
# Why TIER 2 (reversible): datapatch applies the SQL changes shipped with patches
# already present in the home; it is the standard, supported, reversible step
# (`datapatch -rollback`) run inside the same patch window. We gate it with the
# --dry-run default and verify with a postcheck. (The BINARY apply/rollback that
# precedes datapatch is TIER 3 — see references/runbooks.md.)
#
# ROLLBACK: if the SQL apply partially fails or must be backed out, the documented
# backout is `"$DATAPATCH_BIN" -rollback <patch_id> -verbose` followed by
# sql/post_change_verify.sql; if that cannot recover the registry, FLASHBACK DATABASE
# to the guaranteed restore point taken before the window. Full steps + token gate:
# references/runbooks.md#patch-rollback. On --execute this script logs a WARNING if no
# guaranteed restore point exists (it does not create one — see os_patch_coordination
# / backup-and-recovery restore_point.sh — but a missing anchor is surfaced as a risk).
#
#   --dry-run (DEFAULT) run `datapatch -prereq` only (analysis: shows what WOULD be
#                       applied/rolled back) + report the SQL registry; change nothing.
#   --execute           run `datapatch -verbose` to apply, then verify via SQLcl.
#
# Idempotent: datapatch itself is idempotent — if the registry already matches the
# binaries it reports "Nothing to apply/rollback" and we log outcome=noop.
#
# Inputs (env-overridable; NEVER credentials):
#   ODB_ORACLE_HOME    ORACLE_HOME containing OPatch/datapatch  (default $ORACLE_HOME)
#   ODB_ORACLE_SID     SID datapatch should target              (default $ORACLE_SID)
#   ODB_DATAPATCH_BIN  path to datapatch                        (default $OH/OPatch/datapatch)
#   ODB_EXPECT_PATCH   optional patch id to assert present after apply (verify step)
#
# Datapatch authenticates to the DB via local bequeath / OS auth as the patch owner
# (the standard datapatch model); NO credentials are passed here. The SQLcl verify
# step uses the wallet-backed saved connection dba_ai_conn (read-only).
# 19c & 23ai: datapatch flags identical; 23ai reports OJVM via the unified flow. See
# references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="patching"
TASK="datapatch"
TIER="T2"

ORACLE_HOME_T="${ODB_ORACLE_HOME:-${ORACLE_HOME:-}}"
ORACLE_SID_T="${ODB_ORACLE_SID:-${ORACLE_SID:-}}"
DATAPATCH_BIN="${ODB_DATAPATCH_BIN:-}"
EXPECT_PATCH="${ODB_EXPECT_PATCH:-}"

print_banner "$TIER" "REVERSIBLE" "datapatch reconcile SQL registry ; --dry-run default (=-prereq), --execute to apply"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }
for a in "$@"; do case "$a" in -h|--help) usage; exit "$EX_OK";; esac; done

require_dry_run "$@"

if [ -z "$ORACLE_HOME_T" ]; then
  echo "ERROR: ORACLE_HOME not set (export ORACLE_HOME or ODB_ORACLE_HOME)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "ORACLE_HOME unset"
  exit "$EX_USAGE"
fi
[ -z "$DATAPATCH_BIN" ] && DATAPATCH_BIN="$ORACLE_HOME_T/OPatch/datapatch"
[ -n "$ORACLE_SID_T" ] && export ORACLE_SID="$ORACLE_SID_T"
export ORACLE_HOME="$ORACLE_HOME_T"

if ! _odb_assert_no_plaintext_secret "$ORACLE_HOME_T" "$ORACLE_SID_T" "$EXPECT_PATCH"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

# ---- DRY-RUN: datapatch -prereq (analysis) + registry report ----------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "[dry-run] ORACLE_HOME=$ORACLE_HOME_T  ORACLE_SID=${ORACLE_SID_T:-<inherited>}" >&2
  echo "[dry-run] WOULD run on --execute:  \"$DATAPATCH_BIN\" -verbose" >&2
  echo "[dry-run] Running ANALYSIS only now:  \"$DATAPATCH_BIN\" -prereq" >&2
  if [ -x "$DATAPATCH_BIN" ]; then
    set +e
    "$DATAPATCH_BIN" -prereq 2>&1 | _odb_redact
    set -e
  else
    echo "[dry-run] datapatch not executable at '$DATAPATCH_BIN' (still a safe preview)." >&2
  fi
  echo "[dry-run] Current SQL registry (via SQLcl dba_ai_conn, read-only):" >&2
  connect_db "$SKILL" "$TASK" "@$SQL_DIR/registry_patch_status.sql" || true
  log_event "$SKILL" "$TASK" "$TIER" true noop home="$ORACLE_HOME_T" -- "dry-run: datapatch -prereq + registry report; applied nothing"
  exit "$EX_OK"
fi

# ---- EXECUTE ----------------------------------------------------------------
env_precheck() { [ -x "$DATAPATCH_BIN" ]; }
if ! precheck "$SKILL" "$TASK" "$TIER" "datapatch binary present" -- env_precheck; then
  echo "ERROR: datapatch not executable at '$DATAPATCH_BIN'." >&2
  exit "$EX_PRECHECK"
fi

# DB must be OPEN (and PDBs open) for datapatch to reconcile each container.
db_open_precheck() { connect_db "$SKILL" "$TASK" "SELECT open_mode FROM v\$database;" | grep -qi 'READ WRITE'; }
if ! precheck "$SKILL" "$TASK" "$TIER" "database OPEN READ WRITE" -- db_open_precheck; then
  echo "ERROR: database is not OPEN READ WRITE; datapatch needs an open DB (open PDBs too)." >&2
  exit "$EX_PRECHECK"
fi

# Advisory backout-anchor check (non-fatal): warn if no guaranteed restore point
# exists, so a failed reconcile has a documented FLASHBACK backout. Reuses the
# grp_count KEYVAL from patch_readiness.sql.
grp_out="$(connect_db "$SKILL" "$TASK" "SELECT 'KEYVAL grp_count=' || TO_CHAR(COUNT(*)) FROM v\$restore_point WHERE guarantee_flashback_database='YES';" 2>&1 || true)"
if printf '%s' "$grp_out" | grep -q 'KEYVAL grp_count=0'; then
  log_event "$SKILL" "$TASK" "$TIER" false ok grp_count=0 -- "WARNING: no guaranteed restore point exists; a failed datapatch can only be backed out via 'datapatch -rollback' (no FLASHBACK anchor). See references/runbooks.md#patch-rollback"
  echo "WARNING: no guaranteed restore point found. Recommended backout anchor is missing." >&2
  echo "         If datapatch fails mid-PDB, backout is 'datapatch -rollback' only (no FLASHBACK)." >&2
  echo "         Consider creating one first (backup-and-recovery/scripts/restore_point.sh create)." >&2
fi

echo "----- datapatch -verbose -----" >&2
set +e
dp_out="$("$DATAPATCH_BIN" -verbose 2>&1)"
dp_rc=$?
set -e
printf '%s\n' "$dp_out" | _odb_redact

if [ "$dp_rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "datapatch -verbose exited $dp_rc"
  exit "$EX_GENERAL"
fi

# Idempotent no-op detection: datapatch found nothing to do.
if printf '%s' "$dp_out" | grep -qiE 'Nothing to (apply|roll ?back)|No patches'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop home="$ORACLE_HOME_T" -- "datapatch: registry already reconciled (nothing to do)"
  echo "datapatch: nothing to apply/rollback — SQL registry already matches binaries." >&2
  exit "$EX_OK"
fi

# ---- Postcheck via SQLcl MCP (dba_ai_conn) ----------------------------------
dp_verify() {
  local defn="" out
  [ -n "$EXPECT_PATCH" ] && defn="DEFINE PATCH_ID=$EXPECT_PATCH
"
  out="$(connect_db "$SKILL" "$TASK" "${defn}@$SQL_DIR/datapatch_verify.sql")" || return 1
  printf '%s\n' "$out" | _odb_redact
  printf '%s' "$out" | grep -q 'KEYVAL datapatch_verdict=PASS'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "datapatch_verify verdict=PASS" -- dp_verify; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "datapatch ran but registry verification failed (non-SUCCESS rows or INVALID objects)"
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false datapatch_applied 1
log_event "$SKILL" "$TASK" "$TIER" false ok home="$ORACLE_HOME_T" expect="${EXPECT_PATCH:-none}" -- "datapatch applied and SQL registry verified"
exit "$EX_OK"
