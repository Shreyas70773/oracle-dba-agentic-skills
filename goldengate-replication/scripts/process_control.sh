#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | start/stop GoldenGate processes ; --dry-run default ; --execute to act
#
# Start / stop / restart GoldenGate Extract / Replicat / Manager / Distribution-path
# processes for OGG 19c & 21c+ (Classic ggsci OR Microservices adminclient), against
# Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
#
# Why T2 (reversible): START and STOP are each the inverse of the other — a stopped
# process can be started and vice versa; neither drops the process definition nor the
# trail data. We therefore allow self-execution, but gated by the standard dry-run
# default + explicit --execute, with a precheck and a postcheck.
#   NOTE: KILL / DELETE / UNREGISTER / CLEANUP are NOT supported here — those are
#   destructive/structural (T3). See references/runbooks.md#gg-install for those.
#
# Idempotency: the desired end-state is checked first. If the target is ALREADY in the
# requested state (e.g. asked to START something already RUNNING), it is a clean no-op.
#
# Credentials: ggsci/adminclient authenticate via the GG credential store
# (USERIDALIAS / wallet); NEVER a password on the CLI. No SYSDBA. No plaintext.
#
# Usage:
#   process_control.sh start   --group EXT1 [--gg-home DIR] [--mode classic|micro] [--execute]
#   process_control.sh stop    --group REP1 [--execute]
#   process_control.sh restart --group EXT1 [--execute]
#   process_control.sh start   --all-extracts   [--execute]
#   process_control.sh stop    --all-replicats  [--execute]
#
# Options:
#   start|stop|restart           subcommand (required)
#   --group NAME                 a single Extract/Replicat/path name
#   --all-extracts               apply to EXTRACT * (all Extracts)
#   --all-replicats              apply to REPLICAT * (all Replicats)
#   --gg-home DIR                GoldenGate home (else $OGG_HOME / $GG_HOME)
#   --mode classic|micro         CLI flavour (default: auto-detect)
#   --deployment NAME            Microservices deployment (micro mode)
#   --force-stop                 use "STOP <grp> !" (no graceful drain) — still reversible
#   --execute                    actually act (otherwise dry-run preview only)
#   --dry-run                    force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

set -euo pipefail

SKILL="goldengate"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  start|stop|restart) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected start|stop|restart)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

GG_HOME="${OGG_HOME:-${GG_HOME:-}}"
MODE="auto"
DEPLOYMENT=""
GROUP=""
ALL_KIND=""          # "" | extracts | replicats
FORCE_STOP="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --group)         GROUP="${2:?}"; shift 2 ;;
    --all-extracts)  ALL_KIND="extracts"; shift ;;
    --all-replicats) ALL_KIND="replicats"; shift ;;
    --gg-home)       GG_HOME="${2:?}"; shift 2 ;;
    --mode)          MODE="${2:?}"; shift 2 ;;
    --deployment)    DEPLOYMENT="${2:?}"; shift 2 ;;
    --force-stop)    FORCE_STOP="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate target selection ----
if [ -z "$GROUP" ] && [ -z "$ALL_KIND" ]; then
  echo "ERROR: specify --group NAME or --all-extracts / --all-replicats." >&2
  log_event "$SKILL" "proc-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "no target selected"
  exit "$EX_USAGE"
fi
if [ -n "$GROUP" ] && [ -n "$ALL_KIND" ]; then
  echo "ERROR: --group and --all-* are mutually exclusive." >&2
  log_event "$SKILL" "proc-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "conflicting target selection"
  exit "$EX_USAGE"
fi
# Group name must be a sane OGG identifier (no command injection through the name).
if [ -n "$GROUP" ] && ! printf '%s' "$GROUP" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,30}$'; then
  echo "ERROR: --group '$GROUP' is not a valid GoldenGate group name." >&2
  log_event "$SKILL" "proc-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid group name"
  exit "$EX_USAGE"
fi
if ! _odb_assert_no_plaintext_secret "$GG_HOME" "$DEPLOYMENT" "$GROUP"; then
  log_event "$SKILL" "proc-$SUBCMD" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

# Build the OGG target token and a human label. Single source of truth: TARGET drives
# the INFO query, the dry-run preview, and the executed START/STOP verb (matches the .ps1).
# NOTE: scoped wildcards (EXTRACT */REPLICAT *) NOT "ER *" — "ER *" means all Extracts AND
# Replicats, which would widen the blast radius of an --all-replicats request.
if [ -n "$GROUP" ]; then
  TARGET="$GROUP"; LABEL="$GROUP"
elif [ "$ALL_KIND" = "extracts" ]; then
  TARGET="EXTRACT *"; LABEL="all-extracts"
else
  TARGET="REPLICAT *"; LABEL="all-replicats"
fi
TASK="proc-$SUBCMD"

# ---- locate the GoldenGate CLI ----
GG_CLI=""; GG_CLI_KIND=""
detect_cli() {
  if [ "$MODE" = "classic" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/ggsci" ]; then GG_CLI="$GG_HOME/ggsci"; GG_CLI_KIND="classic"; return 0; fi
    command -v ggsci >/dev/null 2>&1 && { GG_CLI="$(command -v ggsci)"; GG_CLI_KIND="classic"; return 0; }
  fi
  if [ "$MODE" = "micro" ] || [ "$MODE" = "auto" ]; then
    if [ -n "$GG_HOME" ] && [ -x "$GG_HOME/bin/adminclient" ]; then GG_CLI="$GG_HOME/bin/adminclient"; GG_CLI_KIND="micro"; return 0; fi
    command -v adminclient >/dev/null 2>&1 && { GG_CLI="$(command -v adminclient)"; GG_CLI_KIND="micro"; return 0; }
  fi
  return 1
}

# Compose the verb-specific OGG command(s) for the chosen target.
# TARGET is the single source of truth (set above), so INFO/dry-run/execute all agree.
gg_command_for() {
  local verb="$1"   # START | STOP
  local sel="$TARGET"
  if [ "$verb" = "STOP" ] && [ "$FORCE_STOP" = "yes" ] && [ -n "$GROUP" ]; then
    printf 'STOP %s !\n' "$sel"
  else
    printf '%s %s\n' "$verb" "$sel"
  fi
}

# Run an arbitrary read-only INFO to learn current state (for idempotency + checks).
gg_info() {
  run_gg_cmds "INFO $TARGET"
}

# Feed commands to the located CLI (classic ggsci or micro adminclient).
run_gg_cmds() {
  local body="$1"
  detect_cli || return "$EX_CONNECT"
  if [ "$GG_CLI_KIND" = "classic" ]; then
    ( cd "$(dirname "$GG_CLI")" && printf '%s\nEXIT\n' "$body" | "./$(basename "$GG_CLI")" ) 2>&1 | _odb_redact
  else
    local connect="CONNECT https://localhost AS ggadmin"
    [ -n "$DEPLOYMENT" ] && connect="$connect DEPLOYMENT $DEPLOYMENT"
    printf '%s\n%s\nEXIT\n' "$connect" "$body" | "$GG_CLI" 2>&1 | _odb_redact
  fi
}

if ! detect_cli; then
  echo "ERROR: could not locate ggsci/adminclient (set --gg-home or \$OGG_HOME)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "GoldenGate CLI not found"
  exit "$EX_CONNECT"
fi
print_banner "$TIER" "REVERSIBLE" "$SUBCMD $LABEL ; --dry-run default ; --execute to act"

# Map subcommand -> ordered verbs.
case "$SUBCMD" in
  start)   VERBS=("START") ;;
  stop)    VERBS=("STOP") ;;
  restart) VERBS=("STOP" "START") ;;
esac

# ---- idempotency: read current state for a single named group ----
# (For --all-* we don't short-circuit; START/STOP * are already no-ops per-process.)
already_in_state() {
  [ -z "$GROUP" ] && return 1
  local want="$1"   # RUNNING | STOPPED
  local info
  info="$(gg_info 2>/dev/null || true)"
  case "$want" in
    RUNNING) printf '%s\n' "$info" | grep -Eqi "RUNNING" ;;
    STOPPED) printf '%s\n' "$info" | grep -Eqi "(STOPPED|ABENDED)" && ! printf '%s\n' "$info" | grep -Eqi "RUNNING" ;;
  esac
}

if [ "$SUBCMD" = "start" ] && already_in_state RUNNING; then
  echo "[noop] $LABEL already RUNNING; nothing to do." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$LABEL" -- "already running; idempotent no-op"
  exit "$EX_OK"
fi
if [ "$SUBCMD" = "stop" ] && already_in_state STOPPED; then
  echo "[noop] $LABEL already STOPPED; nothing to do." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$LABEL" -- "already stopped; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] GoldenGate commands that WOULD run ($GG_CLI_KIND) -----" >&2
  for v in "${VERBS[@]}"; do gg_command_for "$v" >&2; done
  log_event "$SKILL" "$TASK" "$TIER" true noop target="$LABEL" verbs="${VERBS[*]}" -- "dry-run preview; --execute to act"
  exit "$EX_OK"
fi

# ---- EXECUTE ----
# Precheck: the GG CLI responds (Manager/up) so commands won't silently no-op.
gg_precheck() { run_gg_cmds "INFO MANAGER" | grep -Eqi "(Manager|RUNNING|MANAGER)"; }
if ! precheck "$SKILL" "$TASK" "$TIER" "GoldenGate CLI/Manager reachable" -- gg_precheck; then
  exit "$EX_PRECHECK"
fi

for v in "${VERBS[@]}"; do
  CMD="$(gg_command_for "$v")"
  log_event "$SKILL" "$TASK" "$TIER" false ok target="$LABEL" -- "issuing: $CMD"
  if ! run_gg_cmds "$CMD"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$LABEL" -- "command failed: $CMD"
    exit "$EX_GENERAL"
  fi
done

# ---- Postcheck: confirm the resulting state matches the intent (named group only) ----
if [ -n "$GROUP" ]; then
  case "$SUBCMD" in
    start|restart)
      gg_postcheck() { gg_info | grep -Eqi "RUNNING"; }
      DESC="$GROUP RUNNING" ;;
    stop)
      gg_postcheck() { gg_info | grep -Eqi "(STOPPED|ABENDED)"; }
      DESC="$GROUP STOPPED" ;;
  esac
  if ! postcheck "$SKILL" "$TASK" "$TIER" "$DESC" -- gg_postcheck; then
    exit "$EX_POSTCHECK"
  fi
fi

log_event "$SKILL" "$TASK" "$TIER" false ok target="$LABEL" verbs="${VERBS[*]}" -- "GoldenGate $SUBCMD completed"
exit "$EX_OK"
