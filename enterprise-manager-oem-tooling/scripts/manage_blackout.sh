#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# manage_blackout.sh - OEM (Cloud Control) blackout management via emcli.
# Blackouts suppress monitoring/notifications during planned maintenance and are
# inherently REVERSIBLE (create<->stop, the natural undo). Actions:
#   - list   : list blackouts (read-only; always safe)
#   - create : create + immediately start a blackout (idempotent: noop if one with
#              the same name already exists in a started state)
#   - stop   : stop/end an active blackout (idempotent: noop if not active)
#
# Routing: emcli is a HOST-boundary tool; runs as a script (no SQLcl MCP path).
# Repository reads (for idempotency / postcheck) go through dba_ai_conn when
# available, but emcli's own status is authoritative here.
#
# Secrets: emcli must be logged in out-of-band (wallet-backed). No creds on argv.
#
# Usage:
#   manage_blackout.sh list
#   manage_blackout.sh create --name NAME --targets "t1:type;t2:type" \
#       [--reason "REASON"] [--duration HH:MM | --indefinite] --execute
#   manage_blackout.sh stop   --name NAME --execute
#
# 19c & 23ai: emcli create_blackout / stop_blackout / get_blackouts verbs are
# EM-version-driven and identical against either repository DB.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="oem"
TIER="T2"
ODB_EMCLI_BIN="${ODB_EMCLI_BIN:-emcli}"

ACTION="${1:-}"; [ "$#" -gt 0 ] && shift || true
# Preserve original (post-action) args so require_dry_run still sees
# --dry-run/--execute after the parse loop below shifts them away.
ORIG_ARGS=("$@")
NAME=""; TARGETS=""; REASON="Planned maintenance (oracle-dba-oem)"; DURATION=""; INDEFINITE=false

usage() {
  cat >&2 <<EOF
Usage:
  $(basename "$0") list
  $(basename "$0") create --name NAME --targets "t1:type;t2:type" [--reason "R"] [--duration HH:MM | --indefinite] --execute
  $(basename "$0") stop   --name NAME --execute
T2: --dry-run is the DEFAULT (prints the emcli plan, changes nothing). --execute to act.
emcli must already be logged in out-of-band (wallet). No credentials on argv.
EOF
}

case "$ACTION" in
  list|create|stop) : ;;
  -h|--help|"") usage; [ -z "$ACTION" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown action '$ACTION'" >&2; usage; exit "$EX_USAGE" ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)       NAME="${2:?}"; shift 2 ;;
    --targets)    TARGETS="${2:?}"; shift 2 ;;
    --reason)     REASON="${2:?}"; shift 2 ;;
    --duration)   DURATION="${2:?}"; shift 2 ;;
    --indefinite) INDEFINITE=true; shift ;;
    --dry-run|--execute) shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "OEM blackout management via emcli ; --dry-run default, --execute to act"
require_dry_run ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

TASK="blackout-$ACTION"

if ! _odb_assert_no_plaintext_secret "$NAME" "$TARGETS" "$REASON"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext credential pattern in argument"
  exit "$EX_SECRET"
fi
if ! command -v "$ODB_EMCLI_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "emcli binary '$ODB_EMCLI_BIN' not found on PATH"
  exit "$EX_CONNECT"
fi

emcli_session_ok() { "$ODB_EMCLI_BIN" sync >/dev/null 2>&1; }
run_emcli() { local out rc; set +e; out="$("$ODB_EMCLI_BIN" "$@" 2>&1)"; rc=$?; set -e; printf '%s\n' "$out" | _odb_redact; return "$rc"; }

# Does a blackout with this name exist (any state)?
blackout_exists() { "$ODB_EMCLI_BIN" get_blackouts -name="$1" >/dev/null 2>&1; }
# Is it currently active/started? grep the status line (best-effort, EM-version tolerant).
blackout_active() {
  local out; out="$("$ODB_EMCLI_BIN" get_blackouts -name="$1" 2>/dev/null)" || return 1
  printf '%s' "$out" | grep -Eiq 'Started|In Effect'
}

require_arg() { [ -n "$2" ] || { echo "ERROR: $1 required for action '$ACTION'" >&2; usage; exit "$EX_USAGE"; }; }

guard_session() {
  if ! precheck "$SKILL" "$TASK" "$TIER" "emcli session active" -- emcli_session_ok; then
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_PRECHECK" -- "no active emcli session; run 'emcli login' (wallet) out of band first"
    exit "$EX_PRECHECK"
  fi
}

case "$ACTION" in
  list)
    log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "listing OEM blackouts (read-only)"
    run_emcli get_blackouts || true
    exit "$EX_OK" ;;

  create)
    require_arg "--name" "$NAME"; require_arg "--targets" "$TARGETS"
    guard_session
    if blackout_active "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop blackout="$NAME" -- "blackout already active; nothing to create (idempotent noop)"
      exit "$EX_OK"
    fi
    # Build emcli args. -schedule controls duration; -input_file not used (no secrets).
    set -- create_blackout -name="$NAME" -add_targets="$TARGETS" -reason="$REASON"
    if [ "$INDEFINITE" = "true" ]; then
      set -- "$@" -schedule="duration:-1"          # indefinite
    elif [ -n "$DURATION" ]; then
      set -- "$@" -schedule="duration:$DURATION"   # HH:MM
    fi
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN $*" >&2
      echo "[dry-run] (reversible: '$(basename "$0") stop --name $NAME --execute' ends it early)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop blackout="$NAME" -- "dry-run: printed create_blackout plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli "$@"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" blackout="$NAME" -- "create_blackout failed"
      exit "$EX_GENERAL"
    fi
    if ! postcheck "$SKILL" "$TASK" "$TIER" "blackout now exists" -- blackout_exists "$NAME"; then
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false blackouts_created 1
    log_event "$SKILL" "$TASK" "$TIER" false ok blackout="$NAME" -- "blackout created/started (stop to reverse)"
    exit "$EX_OK" ;;

  stop)
    require_arg "--name" "$NAME"
    guard_session
    if ! blackout_active "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop blackout="$NAME" -- "blackout not active; nothing to stop (idempotent noop)"
      exit "$EX_OK"
    fi
    if [ "$ODB_DRY_RUN" = "true" ]; then
      echo "[dry-run] would run: $ODB_EMCLI_BIN stop_blackout -name=\"$NAME\"" >&2
      echo "[dry-run] (reversible: re-create with '$(basename "$0") create ...' to re-blackout)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop blackout="$NAME" -- "dry-run: printed stop_blackout plan; changed nothing"
      exit "$EX_OK"
    fi
    if ! run_emcli stop_blackout -name="$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" blackout="$NAME" -- "stop_blackout failed"
      exit "$EX_GENERAL"
    fi
    if blackout_active "$NAME"; then
      log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" blackout="$NAME" -- "blackout still active after stop"
      exit "$EX_POSTCHECK"
    fi
    emit_metric "$SKILL" "$TASK" "$TIER" false blackouts_stopped 1
    log_event "$SKILL" "$TASK" "$TIER" false ok blackout="$NAME" -- "blackout stopped (monitoring resumed)"
    exit "$EX_OK" ;;
esac
