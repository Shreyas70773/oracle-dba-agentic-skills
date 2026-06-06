#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Escalation per escalation matrix (L1). Maps an incident severity to the next
# escalation tier from the local matrix and (on --execute) records a REVERSIBLE
# escalation note in the incident ledger so the on-call audit trail shows who/what
# tier the incident was escalated to. This is a LEDGER/notification action, not a
# database change — it never touches the DB.
#
# Why T2 not T1: writing the escalation record is reversible (delete the line) but it
# is state-changing (drives paging downstream), so it carries a --dry-run default.
#
# The actual notification transport (pager/email/ticket API) is environment-specific:
# this script renders the escalation decision + records the ledger note, and (if
# ODB_ESCALATE_HOOK is set to an executable) invokes that hook with the decision so a
# site can wire its own pager/Slack/ServiceNow without secrets in this file.
#
# Idempotent: escalating an incident to the SAME tier again today -> no-op.
# Runs anywhere (no Oracle dependency for the matrix lookup). 19c/23ai-agnostic.
#
# Usage:
#   escalate_incident.sh --incident INC0012345 --severity SEV1 [--execute]
#   escalate_incident.sh --incident INC0012345 --severity SEV2          # dry-run (default)
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage).

set -euo pipefail

SKILL="incident"
TASK="escalate"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

LEDGER="${ODB_INCIDENT_LEDGER:-$ODB_LOG_ROOT/$SKILL/incident_ledger.tsv}"
HOOK="${ODB_ESCALATE_HOOK:-}"   # optional site notification hook (executable)

INCIDENT=""
SEVERITY=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --incident <ID> --severity <SEV1|SEV2|SEV3|SEV4> [--execute]
  --incident <ID>   Incident/ticket id (e.g. INC0012345).
  --severity <S>    Incident severity (SEV1 highest .. SEV4 lowest).
  --execute         Record the escalation note (+ run ODB_ESCALATE_HOOK if set).
                    Without it: dry-run preview only (DEFAULT).
  --dry-run         Force preview (default).
  --help            Show this help.
Escalation matrix (default; override per row via ODB_ESC_<SEV>):
  SEV1 -> ${ODB_ESC_SEV1:-DBA-oncall+manager+incident-commander (page now, 15m)}
  SEV2 -> ${ODB_ESC_SEV2:-DBA-oncall (page, 30m)}
  SEV3 -> ${ODB_ESC_SEV3:-DBA-team queue (next business hour)}
  SEV4 -> ${ODB_ESC_SEV4:-backlog / problem record}
No DB connection or credentials used.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --incident) INCIDENT="${2:?value required}"; shift 2 ;;
    --severity) SEVERITY="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$INCIDENT" ] || [ -z "$SEVERITY" ]; then
  echo "ERROR: --incident and --severity are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --incident/--severity"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$INCIDENT" | grep -Eq '^[A-Za-z0-9._-]{3,64}$'; then
  echo "ERROR: --incident '$INCIDENT' is not a valid ticket id." >&2
  exit "$EX_USAGE"
fi
SEVERITY="$(printf '%s' "$SEVERITY" | tr '[:lower:]' '[:upper:]')"
case "$SEVERITY" in
  SEV1|SEV2|SEV3|SEV4) : ;;
  *) echo "ERROR: --severity must be SEV1|SEV2|SEV3|SEV4." >&2; exit "$EX_USAGE" ;;
esac

# Resolve the escalation target from the matrix (env-overridable per severity).
case "$SEVERITY" in
  SEV1) TARGET="${ODB_ESC_SEV1:-DBA-oncall+manager+incident-commander (page now, 15m)}" ;;
  SEV2) TARGET="${ODB_ESC_SEV2:-DBA-oncall (page, 30m)}" ;;
  SEV3) TARGET="${ODB_ESC_SEV3:-DBA-team queue (next business hour)}" ;;
  SEV4) TARGET="${ODB_ESC_SEV4:-backlog / problem record}" ;;
esac

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "escalate $INCIDENT ($SEVERITY) -> $TARGET ; --dry-run default"

TODAY="$(date -u +%Y-%m-%d)"
mkdir -p "$(dirname "$LEDGER")" 2>/dev/null || true
# Idempotency: same incident + severity escalated today already -> no-op.
ESC_KEY="$(printf '\t%s\t%s\tescalate\t%s\t' "$INCIDENT" "$TODAY" "$SEVERITY")"
if [ -f "$LEDGER" ] && grep -qF "$ESC_KEY" "$LEDGER" 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop incident="$INCIDENT" severity="$SEVERITY" -- "already escalated to this tier today; no-op"
  exit "$EX_OK"
fi

LINE="$(printf '%s\t%s\t%s\tescalate\t%s\t%s' "$(_odb_ts)" "$INCIDENT" "$TODAY" "$SEVERITY" "$TARGET")"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would escalate and append to ledger $LEDGER:" >&2
  echo "  $LINE" >&2
  [ -n "$HOOK" ] && echo "  would invoke ODB_ESCALATE_HOOK: $HOOK $INCIDENT $SEVERITY \"$TARGET\"" >&2
  echo "(reversible: remove the line to retract; idempotent: re-escalate same tier today no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop incident="$INCIDENT" severity="$SEVERITY" -- "dry-run preview; --execute to escalate"
  exit "$EX_OK"
fi

printf '%s\n' "$LINE" >> "$LEDGER"

# Optional site notification hook (no secrets here; the hook resolves its own).
if [ -n "$HOOK" ] && [ -x "$HOOK" ]; then
  set +e
  "$HOOK" "$INCIDENT" "$SEVERITY" "$TARGET" >/dev/null 2>&1
  hrc=$?
  set -e
  if [ "$hrc" -ne 0 ]; then
    log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" hook_rc="$hrc" -- "escalation hook returned non-zero (ledger note still recorded)"
  fi
fi

# Postcheck: the escalation line is present in the ledger.
esc_postcheck() { grep -qF "$ESC_KEY" "$LEDGER"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "escalation recorded in ledger" -- esc_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" severity="$SEVERITY" target="$TARGET" -- "incident escalated per matrix"
exit "$EX_OK"
