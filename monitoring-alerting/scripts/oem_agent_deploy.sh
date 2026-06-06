#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# OEM agent deployment & configuration (L2, automation=Yes). Pushes / configures a Cloud
# Control Management Agent on a target host via emcli. Reversible & gated, so T2: DRY-RUN BY
# DEFAULT — no --execute means it only PREVIEWS the emcli calls and changes nothing.
#
# NOTE: enterprise OEM/Cloud Control work is primarily owned by the
# enterprise-manager-oem-tooling skill. This wrapper exists so the monitoring skill can push
# an agent to a NEW monitored host as part of standing up monitoring. For broad OEM lifecycle
# operations, prefer that skill. (The scope table in SKILL.md points there too.)
#
# Idempotent: if the agent is already deployed and UP on the target (emcli get_targets), it
# logs outcome=noop and does nothing. Secrets: emcli authenticates via its own
# `emcli login` / stored credentials / wallet — this script NEVER takes a password on argv
# and refuses plaintext-credential arguments.
#
# Usage:
#   oem_agent_deploy.sh --host HOST --agent-port PORT [--platform NAME] \
#                       [--cred-name NAMED_CRED] [--execute] [--help]
#     --host HOST        Target host to deploy the agent to. REQUIRED.
#     --agent-port PORT  Agent port (default 3872).
#     --platform NAME    Platform string for the agent image (optional; emcli auto-detects).
#     --cred-name NAME   OEM NAMED CREDENTIAL to use for the push (no inline creds).
#     --execute          Actually run the emcli deploy (default: dry-run preview).
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck (emcli not found / not logged in), 8 secret.

set -euo pipefail

SKILL="monitoring"
TASK="oem-agent-deploy-l2"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

HOST=""
AGENT_PORT=3872
PLATFORM=""
CRED_NAME=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --host HOST [--agent-port PORT] [--platform NAME] [--cred-name NAMED_CRED] [--execute]
  --host HOST        Target host for the agent (REQUIRED).
  --agent-port PORT  Agent port (default $AGENT_PORT).
  --platform NAME    Agent image platform (optional).
  --cred-name NAME   OEM named credential for the push (no inline creds).
  --execute          Run the emcli deploy (default: dry-run preview).
  T2: dry-run is the DEFAULT. emcli authenticates via its own login/wallet; no creds on argv.
  Enterprise OEM lifecycle is primarily owned by enterprise-manager-oem-tooling.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host)       HOST="${2:?value required}"; shift 2 ;;
    --agent-port) AGENT_PORT="${2:?value required}"; shift 2 ;;
    --platform)   PLATFORM="${2:?value required}"; shift 2 ;;
    --cred-name)  CRED_NAME="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$HOST" ]; then echo "ERROR: --host is required" >&2; usage; exit "$EX_USAGE"; fi
case "$AGENT_PORT" in ''|*[!0-9]*) echo "ERROR: --agent-port must be an integer" >&2; exit "$EX_USAGE" ;; esac

if ! _odb_assert_no_plaintext_secret "$HOST" "$PLATFORM" "$CRED_NAME"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refused: plaintext secret in arguments (use an OEM named credential)"
  exit "$EX_SECRET"
fi

require_dry_run "$@"
print_banner "$TIER" REVERSIBLE "OEM agent deploy (dry-run default; --execute to act)"

if ! command -v emcli >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "emcli not found on PATH; cannot deploy agent (see enterprise-manager-oem-tooling)"
  exit "$EX_PRECHECK"
fi

# Idempotency: is the agent already a known, UP target on this host?
set +e
EXISTING="$(emcli get_targets -targets="$HOST:oracle_emd" 2>/dev/null)"
set -e
if printf '%s\n' "$EXISTING" | grep -qiE 'oracle_emd'; then
  if printf '%s\n' "$EXISTING" | grep -qiE 'Up|Status=1'; then
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" noop host="$HOST" -- "agent already deployed and UP on host (noop)"
    exit "$EX_OK"
  fi
fi

# The exact emcli command we would run (named cred only; no password on argv).
DEPLOY_CMD="emcli submit_add_host -host_names=\"$HOST\" -platform=\"${PLATFORM:-<auto>}\" -port=$AGENT_PORT"
[ -n "$CRED_NAME" ] && DEPLOY_CMD="$DEPLOY_CMD -credential_name=\"$CRED_NAME\""

if [ "${ODB_DRY_RUN}" = true ]; then
  echo "[dry-run] would deploy OEM agent to $HOST (port $AGENT_PORT):" >&2
  echo "[dry-run]   $DEPLOY_CMD" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop host="$HOST" port="$AGENT_PORT" action=deploy_preview -- "dry-run: previewed agent deploy; pass --execute to act"
  exit "$EX_OK"
fi

# Precheck: emcli must be logged in (read-only verification).
if ! precheck "$SKILL" "$TASK" "$TIER" "emcli authenticated" -- emcli get_targets -limit=1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_PRECHECK" -- "emcli not logged in (run 'emcli login -username=...'); aborting"
  exit "$EX_PRECHECK"
fi

set +e
eval "$DEPLOY_CMD" >&2
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" host="$HOST" rc="$rc" -- "emcli agent deploy failed"
  exit "$EX_GENERAL"
fi

# Postcheck: target now present.
if ! postcheck "$SKILL" "$TASK" "$TIER" "agent target present" \
     -- bash -c "emcli get_targets -targets='$HOST:oracle_emd' | grep -qiE oracle_emd"; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok host="$HOST" port="$AGENT_PORT" action=deploy -- "OEM agent deploy submitted (reversible: emcli delete_target to back out)"
exit "$EX_OK"
