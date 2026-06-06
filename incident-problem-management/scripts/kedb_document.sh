#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Known Error DB (KEDB) documentation (L2). Appends (or, with --update, replaces) a
# Known Error entry for an ORA code in the local KEDB markdown file, so future
# incidents resolve faster: scripts/ora_error_diagnose.{sh,ps1} reads this same file
# and prints the matching entry. Pure documentation — no DB or host change.
#
# Why T2 (reversible): editing the KEDB is reversible (git/file revert) but it is a
# durable change shared by the team, so it carries a --dry-run default to preview the
# rendered entry first.
#
# Idempotent: an entry for the same ORA code already present -> no-op (unless --update,
# which replaces just that anchor block). The file is created if missing.
# 19c/23ai-agnostic (a doc file). No Oracle connection, no credentials.
#
# Usage:
#   kedb_document.sh --code 01555 --title "snapshot too old" \
#     --cause "undo undersized / long query vs heavy DML" \
#     --action "increase UNDO_RETENTION + undo tablespace; tune long-running query" \
#     [--sr 3-1234567890] [--update] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="incident"
TASK="kedb-document"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REF_DIR="$SCRIPT_DIR/../references"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

KEDB_FILE="${ODB_KEDB_FILE:-$REF_DIR/kedb.md}"

CODE=""; TITLE=""; CAUSE=""; ACTION=""; SR=""; UPDATE="no"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --code <NNNNN> --title "<t>" --cause "<c>" --action "<a>" [--sr <id>] [--update] [--execute]
  --code <NNNNN>  Numeric ORA code without ORA- prefix (e.g. 01555, 00600).
  --title "<t>"   Short error title.
  --cause "<c>"   Known cause(s).
  --action "<a>"  Recommended first action / workaround.
  --sr <id>       Optional related Oracle SR / MOS note id.
  --update        Replace the existing entry for this code instead of no-op.
  --execute       Write the entry. Without it: dry-run preview only (DEFAULT).
  --dry-run       Force preview (default).
  --help          Show this help.
Pure documentation (markdown). No DB connection or credentials.
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --code)   CODE="${2:?value required}"; shift 2 ;;
    --title)  TITLE="${2:?value required}"; shift 2 ;;
    --cause)  CAUSE="${2:?value required}"; shift 2 ;;
    --action) ACTION="${2:?value required}"; shift 2 ;;
    --sr)     SR="${2:?value required}"; shift 2 ;;
    --update) UPDATE="yes"; shift ;;
    --execute|--dry-run) shift ;;
    --help|-h) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$CODE" ] || [ -z "$TITLE" ] || [ -z "$CAUSE" ] || [ -z "$ACTION" ]; then
  echo "ERROR: --code, --title, --cause and --action are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$CODE" | grep -Eq '^[0-9]{3,5}$'; then
  echo "ERROR: --code '$CODE' must be 3-5 digits (no ORA- prefix)." >&2; exit "$EX_USAGE"
fi
# Strip tabs/newlines from free-text fields so they stay single markdown lines.
TITLE="$(printf '%s' "$TITLE"   | tr -d '\t\r\n')"
CAUSE="$(printf '%s' "$CAUSE"   | tr -d '\r\n')"
ACTION="$(printf '%s' "$ACTION" | tr -d '\r\n')"
SR="$(printf '%s' "$SR"         | tr -d '\t\r\n')"

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "document KEDB entry ORA-$CODE ; --dry-run default"

ANCHOR="ora-$CODE"
ENTRY="$(cat <<EOF
<a id="$ANCHOR"></a>
### ORA-$CODE — $TITLE
- **Cause:** $CAUSE
- **Recommended action:** $ACTION
- **Related SR / MOS note:** ${SR:-none}
- **Last updated (UTC):** $(_odb_ts)
EOF
)"

ENTRY_EXISTS="no"
if [ -f "$KEDB_FILE" ] && grep -qF "<a id=\"$ANCHOR\">" "$KEDB_FILE" 2>/dev/null; then
  ENTRY_EXISTS="yes"
fi

# Idempotency: entry present and not --update -> no-op.
if [ "$ENTRY_EXISTS" = yes ] && [ "$UPDATE" != yes ]; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop ora_code="$CODE" -- "KEDB entry already exists; use --update to replace; no-op"
  echo "(KEDB already has ORA-$CODE; pass --update to replace it)" >&2
  exit "$EX_OK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $( [ "$ENTRY_EXISTS" = yes ] && echo "REPLACE" || echo "APPEND") KEDB entry in $KEDB_FILE:" >&2
  printf '%s\n' "$ENTRY" >&2
  echo "(reversible: revert the file / git checkout; idempotent: re-run without --update no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop ora_code="$CODE" -- "dry-run preview; --execute to write KEDB entry"
  exit "$EX_OK"
fi

mkdir -p "$(dirname "$KEDB_FILE")" 2>/dev/null || true
if [ ! -f "$KEDB_FILE" ]; then
  cat > "$KEDB_FILE" <<EOF
# Known Error DB (KEDB) — Oracle DBA Incident & Problem Management

Read by scripts/ora_error_diagnose.{sh,ps1}. One entry per ORA code, anchored
\`<a id="ora-<code>">\`. Maintained with scripts/kedb_document.{sh,ps1} (T2).

EOF
fi

if [ "$ENTRY_EXISTS" = yes ]; then
  # Replace the anchor block (anchor line through the line before the next anchor / EOF).
  TMP="$(mktemp)"
  awk -v anchor="$ANCHOR" -v entry="$ENTRY" '
    BEGIN { skipping=0; printed=0 }
    $0 ~ ("<a id=\"" anchor "\">") { print entry; printed=1; skipping=1; next }
    skipping && /^<a id="/ { skipping=0 }
    skipping { next }
    { print }
  ' "$KEDB_FILE" > "$TMP"
  mv "$TMP" "$KEDB_FILE"
else
  printf '\n%s\n' "$ENTRY" >> "$KEDB_FILE"
fi

kedb_postcheck() { grep -qF "<a id=\"$ANCHOR\">" "$KEDB_FILE"; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "KEDB entry present" -- kedb_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok ora_code="$CODE" action="$( [ "$ENTRY_EXISTS" = yes ] && echo replaced || echo appended)" file="$KEDB_FILE" -- "KEDB entry written"
exit "$EX_OK"
