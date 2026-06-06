#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | RMAN recovery-catalog maintenance ; --dry-run preview (default) ; --execute to act
#
# RMAN recovery catalog maintenance (L2): RESYNC CATALOG, REGISTER DATABASE,
# and catalog housekeeping (PURGE of stale repository records via RESYNC and
# 'DELETE ... ' is NOT done here). These are reversible/low-blast-radius repository
# operations: RESYNC pushes controlfile metadata into the catalog; REGISTER is a
# one-time idempotent enrolment; the catalog "purge" here means RESYNC + a guarded
# repository cleanup that never touches physical backups.
#
# NOT in this script (T3 runbook-only — see references/runbooks.md):
#   * DROP CATALOG / UNREGISTER DATABASE (structural/destructive)  -> #drop-catalog
#   * CREATE CATALOG schema bootstrap (one-time DDL by catalog owner) -> #create-catalog
#
# Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
# Idempotent: REGISTER on an already-registered DB is detected and no-op'd; RESYNC
# is inherently safe/repeatable.
#
# Connection model: the RMAN CATALOG connection uses a wallet-backed saved alias
# (env ODB_RMAN_CATALOG, an alias — never user/pass). The TARGET uses ODB_RMAN_TARGET
# (alias) or '/' (OS auth). No credentials are ever placed on argv/env as plaintext.
#
# Usage:
#   catalog_maintenance.sh [--action resync|register|purge|all]
#                          [--execute] [--dry-run] [--help]
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="backup"
TASK="catalog-maint-l2"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

ACTION="all"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--action resync|register|purge|all] [--execute] [--dry-run]
  --action A   resync   -> RESYNC CATALOG (push controlfile metadata to catalog).
               register -> REGISTER DATABASE (idempotent; no-op if already registered).
               purge    -> RESYNC CATALOG and reconcile (housekeeping; no physical deletes).
               all      -> register (if needed) then resync (default).
  --execute    Perform the maintenance (default: preview only).
  --dry-run    Force preview (default).
NOTE: DROP CATALOG / UNREGISTER are T3 and NOT performed here (see references/runbooks.md).
Requires a recovery catalog: set ODB_RMAN_CATALOG to the wallet-backed catalog alias.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)            ACTION="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

case "$ACTION" in resync|register|purge|all) : ;; *) echo "ERROR: invalid --action" >&2; usage; exit "$EX_USAGE" ;; esac

print_banner "$TIER" REVERSIBLE "catalog resync/register/purge; --execute to act"
require_dry_run "$@"

CATALOG="${ODB_RMAN_CATALOG:-}"
TARGET="${ODB_RMAN_TARGET:-/}"

# Must have a catalog alias to do catalog maintenance.
if [ -z "$CATALOG" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "ODB_RMAN_CATALOG (wallet alias) not set; catalog maintenance needs a recovery catalog"
  echo "ERROR: set ODB_RMAN_CATALOG to the wallet-backed RMAN catalog connection alias." >&2
  exit "$EX_USAGE"
fi

# Refuse plaintext-credential aliases (defence in depth).
for v in "$CATALOG" "$TARGET"; do
  case "$v" in
    */*@*|*password=*|*PASSWORD=*)
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "refused plaintext RMAN connection alias"
      exit "$EX_SECRET" ;;
  esac
done

# rman_run <rman-script>: connect TARGET + CATALOG via wallet aliases only.
rman_run() {
  local script="$1"
  if ! command -v rman >/dev/null 2>&1; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "rman binary not found"
    return "$EX_CONNECT"
  fi
  local out rc
  set +e
  out="$(printf '%s\nEXIT;\n' "$script" | rman target "$TARGET" catalog "$CATALOG" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

# Precheck: target reachable (connect_db is a sourced function; pass it directly).
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# Helper: is this database already registered in the catalog?
# READ-ONLY probe: LIST INCARNATION OF DATABASE reads the catalog/controlfile and
# does NOT write to the recovery catalog (unlike RESYNC, which pushes controlfile
# metadata into the catalog). An unregistered DB surfaces RMAN-20001 / "not found
# in recovery catalog"; otherwise it is registered. Safe to run in dry-run.
is_registered() {
  local out
  set +e
  out="$(rman_run "LIST INCARNATION OF DATABASE;")"
  set -e
  if printf '%s\n' "$out" | grep -Eiq 'RMAN-20001|not found in recovery catalog'; then
    return 1   # not registered
  fi
  return 0
}

do_register() {
  # Dry-run MUST change nothing: do not even run the (read-only) probe — just
  # state intent. The execute path probes with the read-only LIST INCARNATION.
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] Would probe registration (LIST INCARNATION, read-only) then REGISTER DATABASE if absent." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop action=register -- "preview; --execute to register (no catalog write in dry-run)"
    return "$EX_OK"
  fi
  # Idempotent: only REGISTER if not already registered (read-only detection).
  if is_registered; then
    log_event "$SKILL" "$TASK" "$TIER" false noop action=register -- "database already registered in catalog; no-op"
    return "$EX_OK"
  fi
  local out rc
  set +e
  out="$(rman_run "REGISTER DATABASE;")"
  rc=$?
  set -e
  printf '%s\n' "$out"
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" action=register -- "REGISTER DATABASE failed"
    return "$rc"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok action=register -- "database registered in catalog"
  return "$EX_OK"
}

do_resync() {
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] Would run: rman target <alias> catalog <alias> -> RESYNC CATALOG;" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop action=resync -- "preview; --execute to resync"
    return "$EX_OK"
  fi
  local out rc
  set +e
  out="$(rman_run "RESYNC CATALOG;")"
  rc=$?
  set -e
  printf '%s\n' "$out"
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" action=resync -- "RESYNC CATALOG failed"
    return "$rc"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok action=resync -- "catalog resynced from controlfile"
  return "$EX_OK"
}

# 'purge' here = RESYNC + repository reconcile (CROSSCHECK in catalog updates record
# status). It does NOT delete physical backups or drop catalog objects.
do_purge() {
  if [ "$ODB_DRY_RUN" = true ]; then
    echo "[dry-run] Would run: RESYNC CATALOG; CROSSCHECK BACKUP; CROSSCHECK ARCHIVELOG ALL; (catalog record reconcile only)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop action=purge -- "preview; --execute to reconcile catalog records"
    return "$EX_OK"
  fi
  local out rc
  set +e
  out="$(rman_run "RESYNC CATALOG; CROSSCHECK BACKUP; CROSSCHECK ARCHIVELOG ALL;")"
  rc=$?
  set -e
  printf '%s\n' "$out"
  if [ "$rc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" action=purge -- "catalog reconcile failed"
    return "$rc"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok action=purge -- "catalog records reconciled (no physical deletes)"
  return "$EX_OK"
}

rc_overall="$EX_OK"
case "$ACTION" in
  register) do_register || rc_overall=$? ;;
  resync)   do_resync   || rc_overall=$? ;;
  purge)    do_purge    || rc_overall=$? ;;
  all)
    do_register || rc_overall=$?
    [ "$rc_overall" -eq "$EX_OK" ] && { do_resync || rc_overall=$?; }
    ;;
esac

if [ "$rc_overall" -ne "$EX_OK" ]; then
  exit "$rc_overall"
fi

# Postcheck (execute mode only): a RESYNC must now succeed cleanly (DB registered + in sync).
if [ "$ODB_DRY_RUN" = false ]; then
  set +e
  pc_out="$(rman_run "RESYNC CATALOG;")"
  set -e
  if printf '%s\n' "$pc_out" | grep -Eiq 'RMAN-2000|error|not found in recovery catalog'; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" -- "post-maintenance resync still reports catalog issues"
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok check="catalog in sync" -- "postcheck passed"
  emit_metric "$SKILL" "$TASK" "$TIER" false catalog_maintenance_ok 1
fi

log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok action="$ACTION" -- "catalog maintenance complete"
exit "$EX_OK"
