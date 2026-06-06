#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | show=T1 read-only ; set/enable=T2 (--dry-run default ; --execute to act)
#
# Data Guard Broker (dgmgrl) configuration for Oracle 19c & 23ai, EE, Data Guard.
#
# This is a HOST/OS operation: dgmgrl is a command-line tool that CANNOT go through
# the SQLcl MCP server (restrict level 4 = no host commands). It runs here as a
# script (mechanism "script") and is a candidate to later front a guarded
# "oracle-dba-ops" MCP. In-DB-only checks still use dba_ai_conn where useful.
#
# Scope (reversible broker actions only):
#   show                                (T1) dgmgrl SHOW CONFIGURATION / DATABASE — read-only.
#   set --property NAME --value VAL [--member DB_UNIQUE_NAME]
#                                       (T2) set a broker property idempotently. If the
#                                       property already equals VAL -> no-op. --dry-run default.
#   enable [--member DB_UNIQUE_NAME]    (T2) ENABLE CONFIGURATION (or a single member).
#                                       Idempotent: already enabled -> no-op.
#
# NOT in scope here (these are T3 -> runbook, never automated):
#   * SWITCHOVER / FAILOVER                  -> references/runbooks.md#switchover , #failover
#   * Protection-mode change (esp. MAX PROT) -> references/runbooks.md#protection-mode-change
#   * ENABLE FAST_START FAILOVER             -> references/runbooks.md#fsfo-enable
#   * REMOVE CONFIGURATION / REMOVE DATABASE -> structural; runbook
#
# AUTH: dgmgrl connects with OS / wallet authentication only — "dgmgrl /" using the
# local OS-authenticated SYSDG/SYSDBA, OR "dgmgrl /@<wallet_alias>" where the alias
# is wallet-backed. NEVER put sys/password@db on the dgmgrl command line. Pass the
# wallet alias with --connect-alias (default dba_ai_conn). No plaintext anywhere.
#
# Usage:
#   dg_broker_config.sh show
#   dg_broker_config.sh set --property LogXptMode --value ASYNC --member STBY_DB [--execute]
#   dg_broker_config.sh set --property DelayMins  --value 0     --member STBY_DB [--execute]
#   dg_broker_config.sh enable [--member STBY_DB] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="data-guard"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

DGMGRL_BIN="${ODB_DGMGRL_BIN:-dgmgrl}"

usage() { sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  show|set|enable) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected show|set|enable)." >&2
     usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")

PROP=""
VAL=""
MEMBER=""
CONNECT_ALIAS="$ODB_CONN_NAME"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --property) PROP="${2:?}"; shift 2 ;;
    --value)    VAL="${2:?}"; shift 2 ;;
    --member)   MEMBER="${2:?}"; shift 2 ;;
    --connect-alias) CONNECT_ALIAS="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Guard: dgmgrl connect alias must be a wallet alias, never user/pass.
case "$CONNECT_ALIAS" in
  */*@*|*password=*|*PASSWORD=*)
    echo "ERROR: --connect-alias must be a wallet TNS alias, never user/pass." >&2
    log_event "$SKILL" "broker-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext alias rejected"
    exit "$EX_SECRET" ;;
esac

# dgmgrl helper: run one or more dgmgrl commands via the wallet connection.
# We connect as "/@alias" (wallet) — never with an inline password. Output is
# redacted before it is shown/logged.
dgmgrl_run() {
  local cmds="$1"
  local out rc
  set +e
  out="$(printf '%s\n' "$cmds" | "$DGMGRL_BIN" -silent "/@${CONNECT_ALIAS}" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" | _odb_redact
  return "$rc"
}

require_dgmgrl() {
  if ! command -v "$DGMGRL_BIN" >/dev/null 2>&1; then
    echo "ERROR: dgmgrl binary '$DGMGRL_BIN' not found on PATH." >&2
    log_event "$SKILL" "broker-$SUBCMD" "${1:-T2}" "${ODB_DRY_RUN:-true}" fail code="$EX_CONNECT" -- "dgmgrl not found"
    exit "$EX_CONNECT"
  fi
}

# ============================ SHOW (T1) ====================================
if [ "$SUBCMD" = "show" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "dgmgrl SHOW CONFIGURATION (read-only)"
  require_dgmgrl "$TIER"
  if ! dgmgrl_run "SHOW CONFIGURATION VERBOSE;
SHOW CONFIGURATION LAG;"; then
    log_event "$SKILL" "broker-show" "$TIER" false fail code="$EX_CONNECT" -- "dgmgrl show failed"
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "broker-show" "$TIER" false ok -- "broker configuration reported"
  exit "$EX_OK"
fi

# ============================ SET / ENABLE (T2) ============================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
require_dgmgrl "$TIER"

if [ "$SUBCMD" = "set" ]; then
  TASK="broker-set"
  print_banner "$TIER" "REVERSIBLE" "set broker property ; --dry-run default ; --execute to act"

  if [ -z "$PROP" ] || [ -z "$VAL" ] || [ -z "$MEMBER" ]; then
    echo "ERROR: set requires --property, --value and --member." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing set args"
    exit "$EX_USAGE"
  fi
  # Refuse properties that change protection posture / failover — those are T3 runbooks.
  case "$PROP" in
    FastStartFailover*|*Protection*)
      echo "ERROR: '$PROP' alters failover/protection posture — that is a TIER-3 change." >&2
      echo "       Use references/runbooks.md (#fsfo-enable / #protection-mode-change)." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" blocked code="$EX_APPROVAL" prop="$PROP" -- "T3 property routed to runbook"
      exit "$EX_APPROVAL" ;;
  esac
  # Property name / member must be simple identifiers (no shell/dgmgrl injection).
  if ! printf '%s' "$PROP" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,63}$'; then
    echo "ERROR: --property '$PROP' is not a valid broker property name." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad property name"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$MEMBER" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,29}$'; then
    echo "ERROR: --member '$MEMBER' is not a valid db_unique_name." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad member name"
    exit "$EX_USAGE"
  fi
  # The value is interpolated into a single-quoted dgmgrl literal. Reject any
  # quote / newline / CR / semicolon so an operator cannot break out of the
  # literal and inject extra dgmgrl commands (e.g. ENABLE FAST_START FAILOVER
  # or a protection-mode change) — that would circumvent the T3 PROP refusal
  # above. Constrain to a conservative allowlist of broker-value characters.
  if printf '%s' "$VAL" | LC_ALL=C grep -q "[\"'\`;]" \
     || printf '%s' "$VAL" | grep -q '[[:cntrl:]]' \
     || ! printf '%s' "$VAL" | grep -Eq '^[A-Za-z0-9_.:+()=, /-]+$'; then
    echo "ERROR: --value contains characters that are not allowed in a broker property value." >&2
    echo "       (no quotes, newlines, carriage returns, semicolons, or other control characters)" >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" prop="$PROP" -- "unsafe property value rejected"
    exit "$EX_USAGE"
  fi

  # Idempotency: read current value first.
  CUR="$(dgmgrl_run "SHOW DATABASE '$MEMBER' '$PROP';" 2>/dev/null | grep -Eo "$PROP *= *'?[^']*'?" | head -n1 | sed -E "s/.*= *'?([^']*)'?/\1/" || true)"
  if [ "$CUR" = "$VAL" ]; then
    echo "[noop] $MEMBER.$PROP already = '$VAL'." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop member="$MEMBER" prop="$PROP" -- "property already at desired value"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run via dgmgrl /@$CONNECT_ALIAS -----" >&2
    echo "EDIT DATABASE '$MEMBER' SET PROPERTY $PROP = '$VAL';" >&2
    echo "(current value: '${CUR:-<unread>}'  ->  desired: '$VAL')" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop member="$MEMBER" prop="$PROP" -- "dry-run preview; --execute to set property"
    exit "$EX_OK"
  fi

  if ! dgmgrl_run "EDIT DATABASE '$MEMBER' SET PROPERTY $PROP = '$VAL';"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" member="$MEMBER" prop="$PROP" -- "EDIT DATABASE SET PROPERTY failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: property now reads back the desired value.
  broker_set_postcheck() {
    dgmgrl_run "SHOW DATABASE '$MEMBER' '$PROP';" | grep -Eq "= *'?$(printf '%s' "$VAL" | sed 's/[][\.*^$/]/\\&/g')'?"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "$MEMBER.$PROP = $VAL" -- broker_set_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok member="$MEMBER" prop="$PROP" -- "broker property set"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "enable" ]; then
  TASK="broker-enable"
  print_banner "$TIER" "REVERSIBLE" "ENABLE broker configuration/member ; --dry-run default ; --execute to act"

  if [ -n "$MEMBER" ] && ! printf '%s' "$MEMBER" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,29}$'; then
    echo "ERROR: --member '$MEMBER' is not a valid db_unique_name." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad member name"
    exit "$EX_USAGE"
  fi

  if [ -n "$MEMBER" ]; then ENABLE_CMD="ENABLE DATABASE '$MEMBER';"; else ENABLE_CMD="ENABLE CONFIGURATION;"; fi

  # Idempotency: is it already enabled? SHOW CONFIGURATION reports SUCCESS/ENABLED.
  STATUS="$(dgmgrl_run "SHOW CONFIGURATION;" 2>/dev/null || true)"
  if printf '%s' "$STATUS" | grep -Eqi 'Configuration Status:[[:space:]]*SUCCESS' && [ -z "$MEMBER" ]; then
    echo "[noop] configuration already enabled (status SUCCESS)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop -- "configuration already enabled"
    exit "$EX_OK"
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] would run via dgmgrl /@$CONNECT_ALIAS -----" >&2
    echo "$ENABLE_CMD" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop member="${MEMBER:-ALL}" -- "dry-run preview; --execute to enable"
    exit "$EX_OK"
  fi

  if ! dgmgrl_run "$ENABLE_CMD"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" member="${MEMBER:-ALL}" -- "ENABLE failed"
    exit "$EX_GENERAL"
  fi

  # Postcheck: configuration status is SUCCESS.
  broker_enable_postcheck() {
    dgmgrl_run "SHOW CONFIGURATION;" | grep -Eqi 'Configuration Status:[[:space:]]*SUCCESS'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "configuration status SUCCESS" -- broker_enable_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok member="${MEMBER:-ALL}" -- "broker configuration enabled"
  exit "$EX_OK"
fi
