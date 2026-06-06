#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_targets.sh - OEM (Cloud Control) target / agent management via emcli.
# Idempotent, reversible target+agent operations against the OMS:
#   - list    : (T1-style) list targets / agents (read-only; always safe)
#   - add     : add a target to monitoring (idempotent: noop if already managed)
#   - sync    : resync / ping a Management Agent (reload/agent resync; re-runnable)
#   - relocate: move a target's monitoring to a different agent (reversible: relocate back)
#   - remove  : remove a target from monitoring (reversible: re-add via 'add')
#
# Routing: emcli is a HOST-boundary tool (OMS/client), NOT reachable through the
# SQLcl MCP server (restrict level 4 = no host commands). It therefore runs as a
# generated script and is a candidate to later front a guarded "oracle-dba-ops" MCP.
# Repository READS for idempotency probes go through dba_ai_conn (sql/*.sql).
#
# Secrets: emcli authenticates via a pre-established session ("emcli login" done out
# of band, credentials from the Oracle Wallet / external store). This script NEVER
# accepts a password on argv/env and refuses plaintext-credential patterns.
#
# Usage:
#   manage_targets.sh list   [--target-type TYPE] [--agent AGENT]
#   manage_targets.sh add     --name NAME --type TYPE --host HOST [--props "k1=v1;k2=v2"] --execute
#   manage_targets.sh sync    --agent AGENT[:PORT] --execute
#   manage_targets.sh relocate --name NAME --type TYPE --to-agent AGENT --execute
#   manage_targets.sh remove  --name NAME --type TYPE --execute
#
# 19c & 23ai: emcli verbs (get_targets, add_target, resyncAgent/resync_agent,
# relocate_targets, delete_target) are EM-version-driven, not DB-version-driven, and
# are identical against a 19c or 23ai repository DB. See references/version-notes.md.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="oem"
TIER="T2"

ODB_EMCLI_BIN="${ODB_EMCLI_BIN:-emcli}"

ACTION="${1:-}"; [ "$#" -gt 0 ] && shift || true

# Preserve the original (post-action) args so require_dry_run can still see
# --dry-run/--execute AFTER the parse loop below shifts them away. Without this,
# the loop consumes --execute and the T2 dry-run default could never be lifted.
ORIG_ARGS=("$@")

NAME=""; TYPE=""; HOST=""; PROPS=""; AGENT=""; TO_AGENT=""; TARGET_TYPE_FILTER=""

usage() {
  cat >&2 <<EOF
Usage:
  $(basename "$0") list   [--target-type TYPE] [--agent AGENT]
  $(basename "$0") add     --name NAME --type TYPE --host HOST [--props "k=v;.."] --execute
  $(basename "$0") sync    --agent AGENT[:PORT] --execute
  $(basename "$0") relocate --name NAME --type TYPE --to-agent AGENT --execute
  $(basename "$0") remove  --name NAME --type TYPE --execute
T2: --dry-run is the DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in (out-of-band, wallet-backed). No credentials on argv.
EOF
}

case "$ACTION" in
  list|add|sync|relocate|remove) : ;;
  -h|--help|"") usage; [ -z "$ACTION" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown action '$ACTION'" >&2; usage; exit "$EX_USAGE" ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)        NAME="${2:?}"; shift 2 ;;
    --type)        TYPE="${2:?}"; shift 2 ;;
    --host)        HOST="${2:?}"; shift 2 ;;
    --props)       PROPS="${2:?}"; shift 2 ;;
    --agent)       AGENT="${2:?}"; shift 2 ;;
    --to-agent)    TO_AGENT="${2:?}"; shift 2 ;;
    --target-type) TARGET_TYPE_FILTER="${2:?}"; shift 2 ;;
    --dry-run|--execute) shift ;;            # consumed by require_dry_run
    --help|-h)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "OEM target/agent management via emcli ; --dry-run default, --execute to act"
require_dry_run ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

TASK="targets-$ACTION"

# Reject plaintext-credential patterns anywhere in the parameters.
if ! _odb_assert_no_plaintext_secret "$NAME" "$TYPE" "$HOST" "$PROPS" "$AGENT" "$TO_AGENT"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext credential pattern in argument; emcli must use a wallet-backed session"
  exit "$EX_SECRET"
fi

if ! command -v "$ODB_EMCLI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "emcli binary '$ODB_EMCLI_BIN' not found on PATH"
  exit "$EX_CONNECT"
fi

# Confirm an emcli session exists (read-only). No login here — login is out-of-band.
emcli_session_ok() { "$ODB_EMCLI_BIN" sync >/dev/null 2>&1; }

run_emcli() {  # echoes (redacted) output, returns emcli rc
  local out rc
  set +e
  out="$("$ODB_EMCLI_BIN" "$@" 2>&1)"; rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

# Idempotency probe: is a named target already registered?
target_exists() {
  local n="$1" t="$2"
  "$ODB_EMCLI_BIN" get_targets -targets="${n}:${t}" >/dev/null 2>&1
}
agent_exists() {
  local a="$1"
  "$ODB_EMCLI_BIN" get_targets -targets="${a}:oracle_emd" >/dev/null 2>&1
}

require_arg() { [ -n "$2" ] || { echo "ERROR: $1 required for action '$ACTION'" >&2; usage; exit "$EX_USAGE"; }; }

# ---- list (read-only; behaves T1 even though wrapper tier is T2) -------------
do_list() {
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "listing OEM targets (read-only)"
  if [ -n "$TARGET_TYPE_FILTER" ]; then
    run_emcli get_targets -targets="$TARGET_TYPE_FILTER" -format="name:csv" || true
  elif [ -n "$AGENT" ]; then
    run_emcli get_targets -targets="${AGENT}:oracle_emd" -format="name:csv" || true
  else
    run_emcli get_targets -format="name:csv" || true
  fi
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "target listing complete"
  exit "$EX_OK"
}

# ---- guard for mutating actions: precheck emcli session ----------------------
guard_session() {
  if ! precheck "$SKILL" "$TASK" "$TIER" "emcli session active" -- emcli_session_ok; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "no active emcli session; run 'emcli login' (wallet) out of band first"
    exit "$EX_PRECHECK"
  fi
}

case "$ACTION" in
  list) do_list ;;

  add)
    require_arg "--name" "$NAME"; require_arg "--type" "$TYPE"; require_arg "--host" "$HOST"
    guard_session
    if target_exists "$NAME" "$TYPE"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$NAME" type="$TYPE" -- "target already managed; nothing to add (idempotent noop)"
      exit "$EX_OK"
    fi
    PLAN="$ODB_EMCLI_BIN add_target -name=\"$NAME\" -type=\"$TYPE\" -host=\"$HOST\""
    [ -n "$PROPS" ] && PLAN="$PLAN -properties=\"$PROPS\""
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $PLAN" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop target="$NAME" -- "dry-run: printed add_target plan; changed nothing"
      exit "$EX_OK"
    fi
    set -- add_target -name="$NAME" -type="$TYPE" -host="$HOST"
    [ -n "$PROPS" ] && set -- "$@" -properties="$PROPS"
    if ! run_emcli "$@"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$NAME" -- "add_target failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "target now managed" -- target_exists "$NAME" "$TYPE"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false targets_added 1
    log_event "$SKILL" "$TASK" "$TIER" false ok target="$NAME" type="$TYPE" -- "target added to monitoring"
    exit "$EX_OK" ;;

  sync)
    require_arg "--agent" "$AGENT"
    guard_session
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN resyncAgent -agent=\"$AGENT\"  (or 'emcli sync' for a ping)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop agent="$AGENT" -- "dry-run: printed agent resync plan; changed nothing"
      exit "$EX_OK"
    fi
    # resyncAgent is repeatable/reversible (re-pushes monitoring config to the agent).
    if ! run_emcli resyncAgent -agent="$AGENT"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" agent="$AGENT" -- "agent resync failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "agent still registered" -- agent_exists "$AGENT"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false agents_resynced 1
    log_event "$SKILL" "$TASK" "$TIER" false ok agent="$AGENT" -- "agent resynced"
    exit "$EX_OK" ;;

  relocate)
    require_arg "--name" "$NAME"; require_arg "--type" "$TYPE"; require_arg "--to-agent" "$TO_AGENT"
    guard_session
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN relocate_targets -src_agent=<current> -dest_agent=\"$TO_AGENT\" -target_name=\"$NAME\" -target_type=\"$TYPE\" -copy_from_src" >&2
      echo "[dry-run] (reversible: relocate back to the source agent to undo)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop target="$NAME" to_agent="$TO_AGENT" -- "dry-run: printed relocate plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli relocate_targets -dest_agent="$TO_AGENT" -target_name="$NAME" -target_type="$TYPE" -copy_from_src; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$NAME" -- "relocate_targets failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "target still managed after relocate" -- target_exists "$NAME" "$TYPE"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false targets_relocated 1
    log_event "$SKILL" "$TASK" "$TIER" false ok target="$NAME" to_agent="$TO_AGENT" -- "target relocated (reverse by relocating back)"
    exit "$EX_OK" ;;

  remove)
    require_arg "--name" "$NAME"; require_arg "--type" "$TYPE"
    guard_session
    if ! target_exists "$NAME" "$TYPE"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$NAME" -- "target not managed; nothing to remove (idempotent noop)"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN delete_target -name=\"$NAME\" -type=\"$TYPE\"" >&2
      echo "[dry-run] (reversible: re-add with '$(basename "$0") add --name $NAME --type $TYPE --host <host> --execute')" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop target="$NAME" -- "dry-run: printed delete_target plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli delete_target -name="$NAME" -type="$TYPE"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$NAME" -- "delete_target failed"
      exit "$EX_GENERAL"
    fi
    if target_exists "$NAME" "$TYPE"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" target="$NAME" -- "target still present after delete"
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false targets_removed 1
    log_event "$SKILL" "$TASK" "$TIER" false ok target="$NAME" -- "target removed from monitoring (re-add to reverse)"
    exit "$EX_OK" ;;
esac
