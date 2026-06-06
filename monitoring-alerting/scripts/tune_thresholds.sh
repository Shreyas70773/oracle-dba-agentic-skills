#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Custom metric / threshold tuning (L2, automation=Partial). Reads/sets an alerting threshold
# in config/thresholds.conf, which the check scripts consume as their defaults. Editing a
# threshold is reversible (the old value is shown and a timestamped .bak is kept), so this is
# T2: DRY-RUN BY DEFAULT — with no --execute it only PREVIEWS the change; --execute writes it.
#
# The "Partial" portion: choosing the RIGHT threshold is a human judgement call (baseline the
# metric first; see references/runbooks.md and version-notes.md). This script automates the
# safe APPLY of a chosen value and the listing/baselining read-out, not the decision.
#
# Idempotent: setting a key to the value it already has logs outcome=noop and writes nothing.
# Plaintext thresholds only — never credentials (guarded).
#
# Usage:
#   tune_thresholds.sh --list
#   tune_thresholds.sh --key KEY [--execute]              # show current value
#   tune_thresholds.sh --key KEY --value N [--execute]    # set (dry-run unless --execute)
#
# Exit codes: 0 ok/noop, 2 usage, 8 secret.

set -euo pipefail

SKILL="monitoring"
TASK="threshold-tuning-l2"
TIER="T2"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

CONF_FILE="$(cd "$(dirname "$0")/../config" 2>/dev/null && pwd)/thresholds.conf"

KEY=""
VALUE=""
LIST=0

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--list] [--key KEY] [--value N] [--execute]
  --list           Print all current thresholds and exit.
  --key KEY        Threshold key to read or set (see config/thresholds.conf).
  --value N        New value to set for --key (numeric). Omit to just read it.
  --execute        Apply the change (default: dry-run preview; old value backed up to .bak).
  T2: dry-run is the DEFAULT. Thresholds only; never credentials.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --list)    LIST=1; shift ;;
    --key)     KEY="${2:?value required}"; shift 2 ;;
    --value)   VALUE="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ ! -f "$CONF_FILE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "missing config: $CONF_FILE"
  exit "$EX_GENERAL"
fi

require_dry_run "$@"
print_banner "$TIER" REVERSIBLE "threshold tuning (dry-run default; --execute to write)"

if [ "$LIST" -eq 1 ]; then
  grep -E '^[A-Za-z0-9_]+=' "$CONF_FILE"
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" ok action=list -- "listed current thresholds (read-only)"
  exit "$EX_OK"
fi

if [ -z "$KEY" ]; then echo "ERROR: --key (or --list) required" >&2; usage; exit "$EX_USAGE"; fi
case "$KEY" in *[!A-Za-z0-9_]*) echo "ERROR: --key must be alnum/underscore" >&2; exit "$EX_USAGE" ;; esac

# Refuse anything credential-shaped (thresholds only).
if ! _odb_assert_no_plaintext_secret "$KEY" "${VALUE:-}"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_SECRET" -- "refused: plaintext secret in arguments"
  exit "$EX_SECRET"
fi

current="$(awk -F= -v k="$KEY" '$1==k{print $2; exit}' "$CONF_FILE")"

# Read-only: just show the current value.
if [ -z "$VALUE" ]; then
  if [ -z "$current" ]; then
    echo "$KEY is not set in $CONF_FILE" >&2
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" ok action=get key="$KEY" value=unset -- "threshold not set"
  else
    echo "$KEY=$current"
    log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" ok action=get key="$KEY" value="$current" -- "current threshold value"
  fi
  exit "$EX_OK"
fi

case "$VALUE" in ''|*[!0-9.]*) echo "ERROR: --value must be numeric" >&2; exit "$EX_USAGE" ;; esac

# Idempotent: no change needed.
if [ "$current" = "$VALUE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN}" noop key="$KEY" value="$VALUE" -- "threshold already at desired value (noop)"
  exit "$EX_OK"
fi

if [ "${ODB_DRY_RUN}" = true ]; then
  echo "[dry-run] would set $KEY: '${current:-<unset>}' -> '$VALUE' in $CONF_FILE" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop key="$KEY" old="${current:-unset}" new="$VALUE" action=set_preview -- "dry-run: previewed threshold change; pass --execute to write"
  exit "$EX_OK"
fi

# --execute: back up, then apply (create-if-missing semantics for the key).
cp -p "$CONF_FILE" "$CONF_FILE.bak.$(date -u +%Y%m%dT%H%M%SZ)" 2>/dev/null || true
tmp="$CONF_FILE.tmp.$$"
if [ -n "$current" ]; then
  awk -F= -v k="$KEY" -v v="$VALUE" 'BEGIN{OFS="="} $1==k{print k,v; next} {print}' "$CONF_FILE" > "$tmp"
else
  cp "$CONF_FILE" "$tmp"; printf '%s=%s\n' "$KEY" "$VALUE" >> "$tmp"
fi
mv "$tmp" "$CONF_FILE"

# Postcheck: the file now holds the new value.
new_now="$(awk -F= -v k="$KEY" '$1==k{print $2; exit}' "$CONF_FILE")"
if [ "$new_now" != "$VALUE" ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_POSTCHECK" key="$KEY" -- "postcheck: threshold not persisted"
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok key="$KEY" old="${current:-unset}" new="$VALUE" action=set -- "threshold updated (backup .bak kept; reversible)"
exit "$EX_OK"
