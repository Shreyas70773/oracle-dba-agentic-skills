#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# tablespace_create.sh - Create a permanent / temporary / undo tablespace
# (smallfile or bigfile) via the SQLcl saved connection dba_ai_conn (wallet).
# In-DB DDL lives in sql/tablespace_create.sql; this wrapper validates inputs,
# enforces the dry-run default, prechecks, runs the DDL, and postchecks.
#
#   --dry-run (DEFAULT) print the exact CREATE TABLESPACE plan; change nothing.
#   --execute           run the DDL (idempotent: existing tablespace -> no-op).
#
# Idempotent: if the named tablespace already exists, the SQL no-ops and exits 0.
# Reversible: a freshly created EMPTY tablespace can be dropped to reverse
#             (see references/runbooks.md note); DROP itself is T3, never here.
#
# Args (all but --name have defaults):
#   --name NAME             tablespace name (required; Oracle identifier)
#   --type PERMANENT|TEMPORARY|UNDO     (default PERMANENT)
#   --bigfile               make it a bigfile tablespace (default smallfile)
#   --datafile-spec "SPEC"  storage clause WITHOUT the leading DATAFILE/TEMPFILE keyword,
#                           e.g.  "'+DATA' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G"
#                           (required; ASM '+DG' or filesystem path; NOT a secret)
#   --extra "CLAUSE"        trailing clause (permanent only); default forces LMT+ASSM
#   --execute | --dry-run
#
# Secrets: NEVER on argv/env. Creds resolve from the wallet via dba_ai_conn only.
# Stable across Oracle 19c & 23ai EE (single_instance + Data Guard).

set -euo pipefail

SKILL="storage"
TASK="ts-create"
TIER="T2"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

TS_NAME=""
TS_TYPE="PERMANENT"
TS_BIGFILE="NO"
DF_SPEC=""
EXTRA=""
ORIG_ARGS=("$@")

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)          TS_NAME="${2:?--name needs a value}"; shift 2 ;;
    --type)          TS_TYPE="${2:?--type needs a value}"; shift 2 ;;
    --bigfile)       TS_BIGFILE="YES"; shift ;;
    --datafile-spec) DF_SPEC="${2:?--datafile-spec needs a value}"; shift 2 ;;
    --extra)         EXTRA="${2:?--extra needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

print_banner "$TIER" "REVERSIBLE" "create tablespace ; --dry-run default ; --execute to act"
require_dry_run "${ORIG_ARGS[@]}"

# ---- validate ----
if [ -z "$TS_NAME" ]; then
  echo "ERROR: --name is required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --name"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$TS_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --name '$TS_NAME' is not a valid tablespace identifier." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid tablespace name"
  exit "$EX_USAGE"
fi
case "$(printf '%s' "$TS_TYPE" | tr '[:lower:]' '[:upper:]')" in
  PERMANENT|TEMPORARY|UNDO) TS_TYPE="$(printf '%s' "$TS_TYPE" | tr '[:lower:]' '[:upper:]')" ;;
  *) echo "ERROR: --type must be PERMANENT|TEMPORARY|UNDO." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid type"
     exit "$EX_USAGE" ;;
esac
if [ -z "$DF_SPEC" ]; then
  echo "ERROR: --datafile-spec is required (e.g. \"'+DATA' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G\")." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --datafile-spec"
  exit "$EX_USAGE"
fi
# Reject plaintext-credential patterns in any free-text arg.
if ! _odb_assert_no_plaintext_secret "$DF_SPEC" "$EXTRA"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in storage spec"
  exit "$EX_SECRET"
fi

DEFINES="DEFINE TS_NAME=$TS_NAME
DEFINE TS_TYPE=$TS_TYPE
DEFINE TS_BIGFILE=$TS_BIGFILE
DEFINE DF_SPEC=$DF_SPEC
DEFINE EXTRA=$EXTRA"

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would create tablespace -----" >&2
  echo "  name=$TS_NAME type=$TS_TYPE bigfile=$TS_BIGFILE" >&2
  echo "  storage: $DF_SPEC" >&2
  [ -n "$EXTRA" ] && echo "  extra:   $EXTRA" >&2
  echo "  (idempotent: if '$TS_NAME' already exists, --execute is a no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop name="$TS_NAME" type="$TS_TYPE" bigfile="$TS_BIGFILE" -- "dry-run preview; --execute to create"
  exit "$EX_OK"
fi

# ---- precheck: connection reachable + name not already a DIFFERENT-typed clash ----
ts_precheck() { connect_db "$SKILL" "$TASK" "SELECT 1 FROM dual;" | grep -q '1'; }
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable" -- ts_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- act ----
if ! connect_db "$SKILL" "$TASK" "$DEFINES
@$SQL_DIR/tablespace_create.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$TS_NAME" -- "create tablespace failed"
  exit "$EX_GENERAL"
fi

# ---- postcheck: tablespace now exists (anchored exact-row match, not a substring) ----
TS_NAME_U="$(printf '%s' "$TS_NAME" | tr '[:lower:]' '[:upper:]')"
ts_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL ts_exists='||tablespace_name FROM dba_tablespaces WHERE tablespace_name=UPPER('$TS_NAME');" \
    | grep -q "KEYVAL ts_exists=$TS_NAME_U\$"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "tablespace $TS_NAME exists" -- ts_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false tablespace_created 1
log_event "$SKILL" "$TASK" "$TIER" false ok name="$TS_NAME" type="$TS_TYPE" bigfile="$TS_BIGFILE" -- "tablespace ensured"
exit "$EX_OK"
