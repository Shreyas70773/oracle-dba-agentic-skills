#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | ALTER SEQUENCE cache size / order (tune contention)
#
# sequence_maintenance.sh - Tune a single named sequence's CACHE / ORDER on Oracle 19c
# & 23ai (EE; single_instance / Data Guard) by running sql/sequence_maintenance.sql
# through the SQLcl saved connection dba_ai_conn (wallet) via connect_db. NOORDER + a
# large CACHE is the standard fix for row-cache / SQ enqueue / "sequence" waits.
#
# WHY T2 (reversible / low-blast-radius): ALTER SEQUENCE ... CACHE only changes how many
# values are pre-allocated per node; it does NOT reset NEXTVAL and loses no data. To
# reverse, ALTER back to the prior cache. Dry-run is DEFAULT (previews the ALTER);
# --execute applies it. We never CREATE or DROP a sequence here (DROP = T3 runbook).
#
# Idempotent: if the sequence already has the requested CACHE/ORDER the ALTER is a no-op.
#
# In-DB only (sqlcl-mcp). No SYSDBA, no plaintext credentials. Run on the PRIMARY (DDL).
#
# Options:
#   --owner OWNER   schema owning the sequence (required)
#   --name NAME     sequence name (required)
#   --cache N       desired cache size (required; >=2, or 0 to request NOCACHE)
#   --order NOORDER|ORDER   default NOORDER (best for RAC scalability)
#   --execute       actually ALTER (otherwise dry-run preview only)
#   --dry-run       force preview (default)
#   -h | --help
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

SKILL="routine-maintenance"
TASK="sequence-maintenance"
TIER="T2"

usage() { sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")
OWNER=""; NAME=""; CACHE=""; ORDERF="NOORDER"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --owner)             OWNER="${2:?}"; shift 2 ;;
    --name)              NAME="${2:?}"; shift 2 ;;
    --cache)             CACHE="${2:?}"; shift 2 ;;
    --order)             ORDERF="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)           usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "ALTER SEQUENCE cache/order ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# --- validate identifiers (no injection via owner/name) ---
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
if [ -z "$OWNER" ] || [ -z "$NAME" ] || [ -z "$CACHE" ]; then
  echo "ERROR: --owner, --name and --cache are all required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi
if ! valid_ident "$OWNER" || ! valid_ident "$NAME"; then
  echo "ERROR: --owner/--name must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid identifier"
  exit "$EX_USAGE"
fi
case "$CACHE" in *[!0-9]*) echo "ERROR: --cache must be a non-negative integer." >&2; exit "$EX_USAGE" ;; esac
case "$(printf '%s' "$ORDERF" | tr '[:lower:]' '[:upper:]')" in
  ORDER|NOORDER) ORDERF="$(printf '%s' "$ORDERF" | tr '[:lower:]' '[:upper:]')" ;;
  *) echo "ERROR: --order must be ORDER|NOORDER." >&2; exit "$EX_USAGE" ;;
esac

if [ "$ODB_DRY_RUN" = true ]; then
  CLAUSE="$( [ "$CACHE" -le 0 ] && echo NOCACHE || echo "CACHE $CACHE" )"
  echo "----- [dry-run] would run: ALTER SEQUENCE \"$OWNER\".\"$NAME\" $CLAUSE $ORDERF -----" >&2
  echo "(idempotent: if already at this CACHE/ORDER, the action is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop owner="$OWNER" name="$NAME" cache="$CACHE" order="$ORDERF" -- "dry-run preview; --execute to alter sequence"
  exit "$EX_OK"
fi

# Precheck: sequence exists. Routed through connect_db; grep the redacted output.
seq_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'FOUND='||COUNT(*) FROM dba_sequences WHERE sequence_owner=UPPER('$OWNER') AND sequence_name=UPPER('$NAME');" \
    | grep -Eq 'FOUND=[1-9]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "sequence $OWNER.$NAME exists" -- seq_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" cache="$CACHE" order="$ORDERF" -- "altering sequence"

if ! connect_db "$SKILL" "$TASK" "DEFINE SEQ_OWNER=$OWNER
DEFINE SEQ_NAME=$NAME
DEFINE SEQ_CACHE=$CACHE
DEFINE SEQ_ORDER=$ORDERF
@$SQL_DIR/sequence_maintenance.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" -- "sequence_maintenance.sql failed"
  exit "$EX_GENERAL"
fi

# Postcheck: sequence now reports the requested cache size.
seq_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF
SELECT 'CACHE='||cache_size FROM dba_sequences WHERE sequence_owner=UPPER('$OWNER') AND sequence_name=UPPER('$NAME');" \
    | grep -Eq "CACHE=$CACHE( |$)|CACHE=0"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "sequence cache applied" -- seq_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false seq_cache "$CACHE"
log_event "$SKILL" "$TASK" "$TIER" false ok owner="$OWNER" name="$NAME" cache="$CACHE" order="$ORDERF" -- "sequence cache/order ensured"
exit "$EX_OK"
