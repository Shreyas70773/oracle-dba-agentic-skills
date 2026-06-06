#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create an application schema (object-owning user) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard. In-DB work runs through SQLcl saved connection
# dba_ai_conn (wallet). The owner is WALLET/EXTERNAL/GLOBAL identified -> NO plaintext
# password set/passed/logged; created ACCOUNT LOCK with the minimal object-creation
# privilege baseline (CREATE SESSION/TABLE/VIEW/SEQUENCE/PROCEDURE/TRIGGER/TYPE/SYNONYM).
#
# Reversibility: removal is the T3 DROP USER runbook (references/runbooks.md#drop-user).
# Idempotent: existing schema -> NOOP creation; baseline privileges re-asserted.
#
# Usage:
#   create_schema.sh --schema APPOWNER --default-ts APPDATA --temp-ts TEMP \
#                    [--quota UNLIMITED] [--auth wallet|external|global] [--ext-name '<DN>'] [--execute]
#
# Options:
#   --schema NAME    schema/owner name (required)
#   --default-ts N   default tablespace (default APPDATA)
#   --temp-ts N      temporary tablespace (default TEMP)
#   --quota VAL      quota on default ts (UNLIMITED or e.g. 2G; default UNLIMITED)
#   --auth TYPE      wallet|external|global (default wallet)
#   --ext-name STR   external/global identity (DN for global; OS name for external)
#   --execute        actually create (otherwise dry-run preview)
#   --dry-run        force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="user-role-access-management"
TASK="schema-create"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "create application schema ; --dry-run default ; --execute to act"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

SCHEMA=""; DEF_TS="APPDATA"; TEMP_TS="TEMP"; QUOTA="UNLIMITED"; AUTH="wallet"; EXT_NAME=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --schema)     SCHEMA="${2:?}"; shift 2 ;;
    --default-ts) DEF_TS="${2:?}"; shift 2 ;;
    --temp-ts)    TEMP_TS="${2:?}"; shift 2 ;;
    --quota)      QUOTA="${2:?}"; shift 2 ;;
    --auth)       AUTH="${2:?}"; shift 2 ;;
    --ext-name)   EXT_NAME="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

if [ -z "$SCHEMA" ] || ! printf '%s' "$SCHEMA" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --schema is required and must be a valid Oracle identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing/invalid --schema"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$AUTH" | tr '[:upper:]' '[:lower:]')" in
  wallet|external|global) : ;;
  *) echo "ERROR: --auth must be wallet|external|global." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad --auth"
     exit "$EX_USAGE" ;;
esac
if printf '%s %s %s' "$SCHEMA" "$EXT_NAME" "$QUOTA" | grep -Eqi 'identified by|password=|/[^ ]+@'; then
  echo "ERROR: plaintext-credential pattern rejected; secrets resolve from the wallet only." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret rejected"
  exit "$EX_SECRET"
fi

AUTH_UC="$(printf '%s' "$AUTH" | tr '[:lower:]' '[:upper:]')"
DEFINES="SCHEMA_NAME=$SCHEMA
DEFINE DEF_TS=$DEF_TS
DEFINE TEMP_TS=$TEMP_TS
DEFINE QUOTA=$QUOTA
DEFINE AUTHTYPE=$AUTH_UC
DEFINE EXTNAME=$EXT_NAME"

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would CREATE SCHEMA owner \"$SCHEMA\" ($AUTH_UC auth) DEFAULT TS=$DEF_TS TEMP=$TEMP_TS QUOTA=$QUOTA ACCOUNT LOCK + object-create baseline -----" >&2
  echo "(idempotent: if the schema already exists, creation is a no-op; baseline privileges are re-asserted)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop schema="$SCHEMA" auth="$AUTH_UC" -- "dry-run preview; --execute to create schema"
  exit "$EX_OK"
fi

# Precheck: the named tablespaces exist.
cs_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name IN (UPPER('$DEF_TS'),UPPER('$TEMP_TS'));" \
    | grep -Eq '(^| )2( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "default/temp tablespaces exist" -- cs_precheck; then
  exit "$EX_PRECHECK"
fi

if ! connect_db "$SKILL" "$TASK" "DEFINE $DEFINES
@$SQL_DIR/create_schema.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" schema="$SCHEMA" -- "create schema failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the schema owner now exists.
cs_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT username FROM dba_users WHERE username = UPPER('$SCHEMA');" \
    | grep -qi "$SCHEMA"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "schema $SCHEMA exists" -- cs_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok schema="$SCHEMA" auth="$AUTH_UC" -- "schema ensured (account LOCK; object-create baseline)"
exit "$EX_OK"
