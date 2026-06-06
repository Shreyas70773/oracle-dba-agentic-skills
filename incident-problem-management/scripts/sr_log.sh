#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Oracle Service Request (SR) logging (L2). Assembles a complete SR package locally —
# a structured SR draft (problem statement, severity, configuration facts pulled
# read-only from dba_ai_conn) plus the diagnostic bundle reference — and records it in
# the SR register. It does NOT auto-submit to My Oracle Support: MOS submission needs
# CSI / SSO credentials and is environment-specific, so the actual upload is left to a
# site hook (ODB_SR_HOOK) or a human, and this script only PREPARES + REGISTERS.
#
# Why T2 (reversible): writing an SR draft / register entry is reversible (delete the
# draft + register line). It carries a --dry-run default so the package is reviewed
# before anything is registered or a hook fires.
#
# Idempotent: an SR draft already prepared for this incident today -> no-op.
# Pulls config facts read-only via SQLcl saved connection dba_ai_conn (wallet).
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard).
#
# Usage:
#   sr_log.sh --incident INC0012345 --severity 2 --summary "ORA-00600 on insert" [--diag <zip>] [--execute]
#   sr_log.sh --incident INC0012345 --severity 2 --summary "..."                  # dry-run (default)
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="incident"
TASK="sr-log"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SR_DIR="${ODB_SR_DIR:-$ODB_LOG_ROOT/$SKILL/sr}"
REGISTER="$SR_DIR/sr_register.tsv"
CONFIG_SQL="$SQL_DIR/sr_config_facts.sql"
HOOK="${ODB_SR_HOOK:-}"   # optional MOS-submission hook (executable; resolves its own CSI/SSO)

INCIDENT=""
MOS_SEV=""
SUMMARY=""
DIAG=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --incident <ID> --severity <1-4> --summary "<text>" [--diag <zipfile>] [--execute]
  --incident <ID>   Internal incident/ticket id (e.g. INC0012345).
  --severity <1-4>  Oracle MOS SR severity (1 = production down .. 4 = minor).
  --summary "<t>"   One-line problem summary for the SR title.
  --diag <zipfile>  Path to the AHF/TFA collection zip to reference (from collect_diagnostics).
  --execute         Prepare draft + register SR (+ run ODB_SR_HOOK). Without it: dry-run (DEFAULT).
  --dry-run         Force preview (default).
  --help            Show this help.
Pulls config facts read-only via dba_ai_conn. Never submits to MOS without a site hook.
No credentials on argv; MOS CSI/SSO live in the wallet / the hook, never here.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --incident) INCIDENT="${2:?value required}"; shift 2 ;;
    --severity) MOS_SEV="${2:?value required}"; shift 2 ;;
    --summary)  SUMMARY="${2:?value required}"; shift 2 ;;
    --diag)     DIAG="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)  usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$INCIDENT" ] || [ -z "$MOS_SEV" ] || [ -z "$SUMMARY" ]; then
  echo "ERROR: --incident, --severity and --summary are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$INCIDENT" | grep -Eq '^[A-Za-z0-9._-]{3,64}$'; then
  echo "ERROR: --incident '$INCIDENT' is not a valid ticket id." >&2; exit "$EX_USAGE"
fi
case "$MOS_SEV" in 1|2|3|4) : ;; *) echo "ERROR: --severity must be 1-4 (MOS scale)." >&2; exit "$EX_USAGE" ;; esac
# Strip control chars / tabs from the summary so it cannot corrupt the TSV register.
SUMMARY="$(printf '%s' "$SUMMARY" | tr -d '\t\r\n')"

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "prepare + register SR for $INCIDENT (MOS sev $MOS_SEV) ; --dry-run default"

if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" \
     -- connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;"; then
  exit "$EX_PRECHECK"
fi

# Gather configuration facts read-only (version, platform, patch level, RAC/DG topology).
CONFIG_FACTS="(config facts unavailable)"
if [ -f "$CONFIG_SQL" ]; then
  set +e
  CONFIG_FACTS="$(connect_db "$SKILL" "$TASK" "@$CONFIG_SQL")"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] && CONFIG_FACTS="(config facts query failed rc=$rc)"
fi

mkdir -p "$SR_DIR" 2>/dev/null || true
TODAY="$(date -u +%Y%m%d)"
DRAFT="$SR_DIR/sr_${INCIDENT}_${TODAY}.md"
REG_KEY="$(printf '\t%s\t%s\tsr_prepared\t' "$INCIDENT" "$TODAY")"

# Idempotency: SR draft already prepared+registered for this incident today -> no-op.
if [ -f "$DRAFT" ] && [ -f "$REGISTER" ] && grep -qF "$REG_KEY" "$REGISTER" 2>/dev/null; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop incident="$INCIDENT" draft="$DRAFT" -- "SR already prepared today; no-op"
  exit "$EX_OK"
fi

render_draft() {
  cat <<EOF
# Oracle Service Request draft - $INCIDENT
- Prepared (UTC): $(_odb_ts)
- Internal incident: $INCIDENT
- Requested MOS severity: $MOS_SEV
- Summary: $SUMMARY
- Diagnostic bundle: ${DIAG:-<attach AHF/TFA zip from scripts/collect_diagnostics.sh>}

## Configuration facts (read-only, from dba_ai_conn)
\`\`\`
$CONFIG_FACTS
\`\`\`

## Problem description (fill in before submitting)
- What happened / first occurrence / frequency:
- Business impact:
- Recent changes (patches, config, load):
- Steps already taken:

## Attachments checklist
- [ ] AHF/TFA diagcollect zip (${DIAG:-not yet attached})
- [ ] Relevant alert.log excerpt + incident trace(s) from ADR
- [ ] For ORA-00600/07445: the full first-occurrence trace and incident package
EOF
}

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would write SR draft: $DRAFT" >&2
  echo "----- [dry-run] would append to register: $REGISTER" >&2
  echo "----- draft preview: -----" >&2
  render_draft >&2
  [ -n "$HOOK" ] && echo "----- would invoke ODB_SR_HOOK: $HOOK $DRAFT $MOS_SEV" >&2
  echo "(reversible: delete the draft + register line; idempotent: re-running today no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop incident="$INCIDENT" -- "dry-run preview; --execute to prepare+register SR"
  exit "$EX_OK"
fi

render_draft > "$DRAFT"
printf '%s\t%s\t%s\tsr_prepared\t%s\t%s\n' "$(_odb_ts)" "$INCIDENT" "$TODAY" "$MOS_SEV" "$DRAFT" >> "$REGISTER"

if [ -n "$HOOK" ] && [ -x "$HOOK" ]; then
  set +e
  "$HOOK" "$DRAFT" "$MOS_SEV" >/dev/null 2>&1
  hrc=$?
  set -e
  [ "$hrc" -ne 0 ] && log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" hook_rc="$hrc" -- "SR hook returned non-zero (draft still prepared)"
fi

sr_postcheck() { [ -f "$DRAFT" ] && grep -qF "$REG_KEY" "$REGISTER"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "SR draft + register entry present" -- sr_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" mos_severity="$MOS_SEV" draft="$DRAFT" -- "SR package prepared and registered"
echo "SR draft ready for review/submission: $DRAFT" >&2
exit "$EX_OK"
