#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Incident triage + acknowledgment (L1). Runs the read-only triage snapshot through
# the SQLcl saved connection dba_ai_conn (wallet), classifies severity from the
# KEYVAL hints, and (on --execute) writes a REVERSIBLE acknowledgment note to the
# local incident ledger so the on-call record shows the incident was picked up.
#
# Why T2 not T1: triage itself is read-only, but "acknowledge" records state (a
# ledger note / heartbeat). That write is reversible (delete the note) and low blast
# radius, so it is T2 with a --dry-run default. The triage REPORT always runs (read).
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). Idempotent:
# acknowledging an incident id already acknowledged today -> no-op.
#
# Usage:
#   incident_triage.sh --incident INC0012345 [--source alert] [--execute]
#   incident_triage.sh --incident INC0012345            # dry-run preview (default)
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect).

set -euo pipefail

SKILL="incident"
TASK="incident-triage-ack"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SQL_FILE="$SQL_DIR/incident_triage.sql"
LEDGER="${ODB_INCIDENT_LEDGER:-$ODB_LOG_ROOT/$SKILL/incident_ledger.tsv}"

INCIDENT=""
SOURCE="manual"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --incident <ID> [--source <s>] [--execute]
  --incident <ID>   Incident/ticket id to triage and acknowledge (e.g. INC0012345).
  --source <s>      Where the alert originated (alert|oem|monitoring|manual). Default manual.
  --execute         Write the acknowledgment note. Without it: dry-run preview only (DEFAULT).
  --dry-run         Force preview (default).
  --help            Show this help.
Triage report is read-only and always runs. Acknowledgment is T2 (reversible).
Uses SQLcl saved connection dba_ai_conn; no credentials accepted on argv.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --incident) INCIDENT="${2:?value required}"; shift 2 ;;
    --source)   SOURCE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$INCIDENT" ]; then
  echo "ERROR: --incident <ID> is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --incident"
  exit "$EX_USAGE"
fi
# Sanitize the incident id (alphanumeric ticket id; blocks injection into the ledger).
if ! printf '%s' "$INCIDENT" | grep -Eq '^[A-Za-z0-9._-]{3,64}$'; then
  echo "ERROR: --incident '$INCIDENT' is not a valid ticket id." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid incident id"
  exit "$EX_USAGE"
fi

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "triage report (read) + acknowledge (T2, reversible) ; --dry-run default"

if [ ! -f "$SQL_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_GENERAL" -- "missing SQL: $SQL_FILE"
  exit "$EX_GENERAL"
fi

# Precheck: dba_ai_conn reachable (read-only probe). connect_db is a sourced function.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# --- Triage report (always runs; read-only) ---
log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" ok incident="$INCIDENT" -- "collecting triage snapshot (read-only)"
set +e
REPORT="$(connect_db "$SKILL" "$TASK" "@$SQL_FILE")"
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$rc" incident="$INCIDENT" -- "triage query failed"
  exit "$rc"
fi
printf '%s\n' "$REPORT"

SEVERITY="$(printf '%s\n' "$REPORT" | sed -n 's/.*KEYVAL severity_hint=\([^ ]*\).*/\1/p' | tail -1)"
SEVERITY="${SEVERITY:-SEV3}"
emit_metric "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" triage_severity "$SEVERITY"
echo "----- triage severity hint for $INCIDENT: $SEVERITY -----" >&2

# --- Acknowledgment (T2, reversible) ---
TODAY="$(date -u +%Y-%m-%d)"
mkdir -p "$(dirname "$LEDGER")" 2>/dev/null || true
# Idempotency: an ack for this incident already recorded today -> no-op.
if [ -f "$LEDGER" ] && grep -q "	$INCIDENT	$TODAY	ack	" "$LEDGER" 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop incident="$INCIDENT" severity="$SEVERITY" -- "already acknowledged today; no-op"
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would append ack to ledger $LEDGER:" >&2
  echo "  $(_odb_ts)	$INCIDENT	$TODAY	ack	$SEVERITY	$SOURCE" >&2
  echo "(reversible: remove the line to un-acknowledge; idempotent: re-running today no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop incident="$INCIDENT" severity="$SEVERITY" -- "dry-run preview; --execute to acknowledge"
  exit "$EX_OK"
fi

printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(_odb_ts)" "$INCIDENT" "$TODAY" "ack" "$SEVERITY" "$SOURCE" >> "$LEDGER"

# Postcheck: the ack line is now present.
ack_postcheck() { grep -q "	$INCIDENT	$TODAY	ack	" "$LEDGER"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "ack recorded in ledger" -- ack_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" severity="$SEVERITY" source="$SOURCE" -- "incident acknowledged"
exit "$EX_OK"
