#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Alert acknowledgment & ticket creation (L1). Takes a finding (alert key + summary) and
# creates/acknowledges a ticket via the configured ITSM hook. Reversible & low blast-radius
# (a ticket can be cancelled/closed), so it is T2: DRY-RUN BY DEFAULT — with no flags it
# only PREVIEWS the ITSM call and changes nothing; pass --execute to actually call out.
#
# Idempotent: dedupes on a STABLE alert key. State is kept in a small dedupe ledger under the
# canonical log dir; a re-run for the same key within the dedupe window logs outcome=noop and
# does NOT open a duplicate ticket (it acknowledges/updates instead, if the hook supports it).
#
# Secrets: the ITSM hook (ODB_ITSM_HOOK, an executable) resolves its OWN credentials from the
# environment / Oracle Wallet / OS keystore. This script NEVER takes a token/URL-with-creds on
# argv and refuses plaintext-credential arguments via the shared guard.
#
# Usage:
#   raise_ticket.sh --key KEY --summary "TEXT" [--severity SEV] [--source CHECK] \
#                   [--dedupe-mins N] [--execute] [--help]
#     --key KEY        Stable alert key (e.g. monitoring:tablespace:USERS:critical). REQUIRED.
#     --summary TEXT   Human summary for the ticket body. REQUIRED.
#     --severity SEV   info|warning|critical (default warning).
#     --source CHECK   Originating check id (e.g. tablespace-l1). Optional.
#     --dedupe-mins N  Suppress duplicate opens for the same key within N minutes (default 240).
#     --execute        Actually call the ITSM hook (default is dry-run preview).
#
# Exit codes: 0 ok/noop, 2 usage, 5 dry-run guard (only if a non-previewable step is hit), 8 secret.

set -euo pipefail

SKILL="monitoring"
TASK="alert-ticket-l1"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

KEY=""
SUMMARY=""
SEVERITY="warning"
SOURCE=""
DEDUPE_MINS=240

LEDGER_DIR="$ODB_LOG_ROOT/$SKILL"
LEDGER_FILE="$LEDGER_DIR/ticket-dedupe.ledger"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --key KEY --summary "TEXT" [--severity SEV] [--source CHECK] [--dedupe-mins N] [--execute]
  --key KEY        Stable alert key (REQUIRED) used for idempotent dedupe.
  --summary TEXT   Ticket summary (REQUIRED).
  --severity SEV   info|warning|critical (default $SEVERITY).
  --source CHECK   Originating check id.
  --dedupe-mins N  Dedupe window in minutes (default $DEDUPE_MINS).
  --execute        Call the configured ITSM hook (\$ODB_ITSM_HOOK). Default: dry-run preview.
  T2: dry-run is the DEFAULT. No plaintext creds; the hook resolves its own secrets.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --key)        KEY="${2:?value required}"; shift 2 ;;
    --summary)    SUMMARY="${2:?value required}"; shift 2 ;;
    --severity)   SEVERITY="${2:?value required}"; shift 2 ;;
    --source)     SOURCE="${2:?value required}"; shift 2 ;;
    --dedupe-mins) DEDUPE_MINS="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run below
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$KEY" ] || [ -z "$SUMMARY" ]; then
  echo "ERROR: --key and --summary are required" >&2; usage; exit "$EX_USAGE"
fi
case "$DEDUPE_MINS" in ''|*[!0-9]*) echo "ERROR: --dedupe-mins must be an integer" >&2; exit "$EX_USAGE" ;; esac

# Refuse plaintext secrets anywhere on argv (the hook handles its own auth).
if ! _odb_assert_no_plaintext_secret "$KEY" "$SUMMARY" "$SEVERITY" "$SOURCE"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refused: plaintext secret in arguments"
  exit "$EX_SECRET"
fi

require_dry_run "$@"
print_banner "$TIER" REVERSIBLE "ITSM ticket create/ack (dry-run default; --execute to act)"

mkdir -p "$LEDGER_DIR" 2>/dev/null || true

now_epoch="$(date -u +%s)"
window_secs=$((DEDUPE_MINS * 60))

# Idempotency: has this key been ticketed within the dedupe window?
last_epoch=""
if [ -f "$LEDGER_FILE" ]; then
  last_epoch="$(awk -F'\t' -v k="$KEY" '$1==k{print $2}' "$LEDGER_FILE" | tail -1)"
fi
is_dup=0
if [ -n "$last_epoch" ] && [ $((now_epoch - last_epoch)) -lt "$window_secs" ]; then
  is_dup=1
fi

HOOK="${ODB_ITSM_HOOK:-}"

if [ "$is_dup" -eq 1 ]; then
  # Re-run within window -> acknowledge/update, never open a duplicate.
  if [ "${ODB_DRY_RUN}" = true ]; then
    echo "[dry-run] would ACK/update existing ticket for key='$KEY' (within dedupe window); no new ticket." >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop key="$KEY" action=ack -- "dry-run: existing ticket within dedupe window; would acknowledge, not duplicate"
    exit "$EX_OK"
  fi
  if [ -n "$HOOK" ] && command -v "$HOOK" >/dev/null 2>&1; then
    "$HOOK" ack --key "$KEY" --severity "$SEVERITY" --summary "$SUMMARY" --source "$SOURCE" >&2 || true
  fi
  log_event "$SKILL" "$TASK" "$TIER" false noop key="$KEY" action=ack -- "ticket already open within dedupe window; acknowledged (idempotent, no duplicate)"
  exit "$EX_OK"
fi

# Not a duplicate -> open (or preview the open).
if [ "${ODB_DRY_RUN}" = true ]; then
  echo "[dry-run] would OPEN ticket: key='$KEY' severity='$SEVERITY' source='$SOURCE'" >&2
  echo "[dry-run]   summary: $SUMMARY" >&2
  echo "[dry-run]   hook: ${HOOK:-<unset ODB_ITSM_HOOK>} open --key ... --severity ... --summary ..." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop key="$KEY" severity="$SEVERITY" source="$SOURCE" action=open_preview -- "dry-run: previewed ticket open; pass --execute to act"
  exit "$EX_OK"
fi

# --execute path: require a configured hook.
if [ -z "$HOOK" ] || ! command -v "$HOOK" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" key="$KEY" -- "ODB_ITSM_HOOK not set or not executable; cannot open ticket"
  exit "$EX_GENERAL"
fi

set +e
"$HOOK" open --key "$KEY" --severity "$SEVERITY" --summary "$SUMMARY" --source "$SOURCE" >&2
hook_rc=$?
set -e
if [ "$hook_rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" key="$KEY" rc="$hook_rc" -- "ITSM hook failed to open ticket"
  exit "$EX_GENERAL"
fi

# Record in the dedupe ledger (idempotent: future re-runs ACK instead of duplicate).
printf '%s\t%s\t%s\n' "$KEY" "$now_epoch" "$SEVERITY" >> "$LEDGER_FILE" 2>/dev/null || true

# Postcheck: the key is now present in the ledger.
if ! grep -q "^$KEY	" "$LEDGER_FILE" 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" key="$KEY" -- "postcheck: dedupe ledger not updated after open"
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok key="$KEY" severity="$SEVERITY" source="$SOURCE" action=open -- "ITSM ticket opened (idempotent dedupe recorded)"
exit "$EX_OK"
