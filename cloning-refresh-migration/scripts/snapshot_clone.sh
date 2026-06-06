#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Snapshot / storage-based clone orchestration for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# What it does (the REVERSIBLE, T2 part of snapshot cloning):
#   * --action begin    : put the database into hot-backup mode so a storage/ASM/NFS
#                         snapshot of the OPEN database is application-consistent
#                         (ALTER DATABASE BEGIN BACKUP). Reversible by `end`.
#   * --action end      : take the database OUT of hot-backup mode (ALTER DATABASE
#                         END BACKUP). The natural rollback of `begin`.
#   * --action snapshot : invoke the SITE storage-snapshot hook (--snap-cmd) BETWEEN
#                         begin and end, capturing the volume(s). The hook is your
#                         array/zfs/NetApp/ASM command; this script only orchestrates
#                         and logs — it does not embed vendor logic.
#   * --action provision: full safe sequence begin -> snapshot hook -> end, so a single
#                         --execute produces a consistent storage snapshot and always
#                         restores normal mode (END BACKUP) even on hook failure.
#
# This is the L1/L2 automation that the T3 "snapshot clone mount/recover" runbook
# depends on. Mounting the snapshot as a NEW database, renaming, and OPEN RESETLOGS
# are DESTRUCTIVE/structural and live in references/runbooks.md#snapshot-clone — NOT here.
#
# Idempotent: `begin` is a no-op if already in BEGIN BACKUP; `end` is a no-op if no
# files are ACTIVE. Re-running provision is safe.
#
# Credentials: in-DB calls go through the SQLcl saved wallet connection dba_ai_conn.
# The storage snapshot hook is an opaque OS command supplied by the operator; it must
# not contain plaintext DB credentials (guarded).
#
# Usage:
#   snapshot_clone.sh --action provision --snap-cmd "/opt/site/snap_take.sh VOLGRP" [--execute]
#   snapshot_clone.sh --action begin   [--execute]
#   snapshot_clone.sh --action end     [--execute]
#   snapshot_clone.sh --action snapshot --snap-cmd "<cmd>" [--execute]
#
# Options:
#   --action begin|end|snapshot|provision   (required)
#   --snap-cmd "<command>"   site storage-snapshot command (required for snapshot/provision)
#   --pdb NAME               informational tag for logs (snapshot is at storage layer, whole-CDB)
#   --execute                actually act (otherwise dry-run preview only)
#   --dry-run                force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

set -euo pipefail

SKILL="cloning"
TASK="snapshot-clone"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "snapshot clone orchestration ; --dry-run default ; --execute to act"

usage() { sed -n '2,52p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

ACTION=""
SNAP_CMD=""
PDB=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --action)   ACTION="${2:?}"; shift 2 ;;
    --snap-cmd) SNAP_CMD="${2:?}"; shift 2 ;;
    --pdb)      PDB="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run
    -h|--help)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

case "$ACTION" in
  begin|end|snapshot|provision) : ;;
  "") echo "ERROR: --action is required (begin|end|snapshot|provision)." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --action"
      exit "$EX_USAGE" ;;
  *)  echo "ERROR: --action must be begin|end|snapshot|provision." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad action '$ACTION'"
      exit "$EX_USAGE" ;;
esac

if { [ "$ACTION" = "snapshot" ] || [ "$ACTION" = "provision" ]; } && [ -z "$SNAP_CMD" ]; then
  echo "ERROR: --snap-cmd is required for action '$ACTION'." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --snap-cmd for $ACTION"
  exit "$EX_USAGE"
fi

# Guard: storage hook must not carry plaintext DB creds.
case "$SNAP_CMD" in
  */*@*|*password=*|*PASSWORD=*|*"identified by "*)
    echo "ERROR: --snap-cmd appears to contain plaintext credentials; refused." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in snap-cmd"
    exit "$EX_SECRET" ;;
esac

# ---- SQL snippets (run-sql via dba_ai_conn) -------------------------------------
SQL_BEGIN="WHENEVER SQLERROR EXIT 1
ALTER DATABASE BEGIN BACKUP;"
SQL_END="WHENEVER SQLERROR EXIT 1
ALTER DATABASE END BACKUP;"
# Count of datafiles currently ACTIVE (in hot-backup mode).
SQL_ACTIVE_CNT="SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT COUNT(*) FROM v\$backup WHERE status = 'ACTIVE';"

active_count() {
  connect_db "$SKILL" "$TASK" "$SQL_ACTIVE_CNT" 2>/dev/null | grep -Eo '^[0-9]+' | head -n1 || echo ""
}

do_begin() {
  local cnt; cnt="$(active_count)"
  if [ -n "$cnt" ] && [ "$cnt" -gt 0 ] 2>/dev/null; then
    echo "[noop] database already in BEGIN BACKUP ($cnt file(s) ACTIVE)." >&2
    log_event "$SKILL" "$TASK" "$TIER" false noop active="$cnt" -- "begin backup already active; idempotent no-op"
    return 0
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "issuing ALTER DATABASE BEGIN BACKUP"
  connect_db "$SKILL" "$TASK" "$SQL_BEGIN"
}

do_end() {
  local cnt; cnt="$(active_count)"
  if [ -n "$cnt" ] && [ "$cnt" -eq 0 ] 2>/dev/null; then
    echo "[noop] no datafiles ACTIVE; database already out of hot-backup mode." >&2
    log_event "$SKILL" "$TASK" "$TIER" false noop active=0 -- "end backup already done; idempotent no-op"
    return 0
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok -- "issuing ALTER DATABASE END BACKUP"
  connect_db "$SKILL" "$TASK" "$SQL_END"
}

do_snapshot_hook() {
  echo "[snapshot] invoking site storage hook: $SNAP_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" false ok hook="present" -- "invoking storage snapshot hook"
  # Run the opaque hook; capture rc. Output is redacted before logging/echo.
  set +e
  local out rc
  out="$(eval "$SNAP_CMD" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact >&2
  return "$rc"
}

# ---- DRY-RUN path ---------------------------------------------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] snapshot clone plan (action=$ACTION) -----" >&2
  case "$ACTION" in
    begin)    echo "WOULD run via dba_ai_conn: ALTER DATABASE BEGIN BACKUP;" >&2 ;;
    end)      echo "WOULD run via dba_ai_conn: ALTER DATABASE END BACKUP;" >&2 ;;
    snapshot) echo "WOULD invoke storage hook: $SNAP_CMD" >&2 ;;
    provision)
      echo "WOULD: 1) ALTER DATABASE BEGIN BACKUP;" >&2
      echo "WOULD: 2) invoke storage hook: $SNAP_CMD" >&2
      echo "WOULD: 3) ALTER DATABASE END BACKUP; (always, even if hook fails)" >&2 ;;
  esac
  echo "NOTE: mounting/renaming the snapshot as a new DB is TIER-3; see runbooks.md#snapshot-clone" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop action="$ACTION" pdb="${PDB:-none}" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# ---- EXECUTE path ---------------------------------------------------------------
# Precheck: DB reachable and datafiles snapshot-safe.
snap_precheck() { connect_db "$SKILL" "$TASK" "@$SQL_DIR/snapshot_clone_readiness.sql"; }
if ! precheck "$SKILL" "$TASK" "$TIER" "datafiles snapshot-safe" -- snap_precheck; then
  exit "$EX_PRECHECK"
fi

RC=0
case "$ACTION" in
  begin)    do_begin || RC=$? ;;
  end)      do_end   || RC=$? ;;
  snapshot) do_snapshot_hook || RC=$? ;;
  provision)
    # Safe sequence: ALWAYS end-backup even if the hook fails (trap guarantees it).
    do_begin || RC=$?
    if [ "$RC" -eq 0 ]; then
      # Ensure END BACKUP runs no matter what the hook does.
      trap 'do_end || true' EXIT
      do_snapshot_hook || RC=$?
      trap - EXIT
      do_end || { [ "$RC" -eq 0 ] && RC=$?; }
    fi
    ;;
esac

if [ "$RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" action="$ACTION" rc="$RC" -- "snapshot clone action failed"
  exit "$EX_GENERAL"
fi

# Postcheck: after begin -> some files ACTIVE ; after end/snapshot/provision -> none ACTIVE.
snap_postcheck() {
  local cnt; cnt="$(active_count)"
  case "$ACTION" in
    begin)    [ -n "$cnt" ] && [ "$cnt" -gt 0 ] 2>/dev/null ;;
    *)        [ -n "$cnt" ] && [ "$cnt" -eq 0 ] 2>/dev/null ;;
  esac
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "hot-backup state as expected after $ACTION" -- snap_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false snapshot_action_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok action="$ACTION" pdb="${PDB:-none}" -- "snapshot clone action completed"
exit "$EX_OK"
