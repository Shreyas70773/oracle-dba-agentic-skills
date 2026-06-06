#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | add a datafile to a smallfile permanent tablespace ; --dry-run preview (default) ; --execute to act
#
# Add datafile to tablespace (L1, T2). Wraps sql/add_datafile.sql, run in-DB through
# the SQLcl MCP saved connection dba_ai_conn (wallet-backed). Reversible/low-blast:
# a freshly added EMPTY datafile can be dropped (DROP DATAFILE is T3, see runbook).
#
# Idempotent: if a datafile matching --tag already exists in the tablespace, the SQL
# detects it and returns NOOP (exit 0). dry-run is DEFAULT; --execute to act.
#
# Usage:
#   add_datafile.sh --tablespace USERS --spec "'/u02/oradata/CDB/users02.dbf' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G" --tag users02.dbf [--execute|--dry-run]
#   add_datafile.sh --tablespace APP   --spec "'+DATA' SIZE 10G AUTOEXTEND ON NEXT 512M MAXSIZE UNLIMITED" --tag app_df3 --execute
#
# Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dry-run guard, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="storage"
TASK="add-datafile-l1"
TIER="T2"
SQL_DIR="$(cd "$(dirname "$0")/../sql" && pwd)"

. "$(dirname "$0")/../../_common/scripts/lib.sh"

TS_NAME=""
DF_SPEC=""
DF_TAG=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --tablespace NAME --spec "<datafile clause>" [--tag TAG] [--execute] [--dry-run]
  --tablespace NAME  Existing SMALLFILE permanent tablespace.
  --spec "..."       Datafile clause WITHOUT the leading DATAFILE keyword, e.g.
                     "'/u02/oradata/CDB/users02.dbf' SIZE 5G AUTOEXTEND ON NEXT 256M MAXSIZE 50G"
  --tag TAG          Unique substring of the new file path/alias for idempotency
                     (defaults to a derived token from --spec).
  --execute          Perform the ADD DATAFILE (default: preview only).
  --dry-run          Force preview (default).
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tablespace) TS_NAME="${2:?value required}"; shift 2 ;;
    --spec)       DF_SPEC="${2:?value required}"; shift 2 ;;
    --tag)        DF_TAG="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;   # consumed by require_dry_run
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

[ -n "$TS_NAME" ] || { echo "ERROR: --tablespace required" >&2; usage; exit "$EX_USAGE"; }
[ -n "$DF_SPEC" ] || { echo "ERROR: --spec required" >&2; usage; exit "$EX_USAGE"; }

# Validate tablespace name is a plain identifier (defence-in-depth vs injection).
case "$TS_NAME" in
  *[!A-Za-z0-9_\$#]*) echo "ERROR: invalid tablespace name '$TS_NAME'" >&2; exit "$EX_USAGE" ;;
esac
# Reject anything that looks like an inline credential in the spec.
if ! _odb_assert_no_plaintext_secret "$DF_SPEC"; then exit "$EX_SECRET"; fi

# Derive a tag if none supplied: first quoted path/alias token in the spec.
if [ -z "$DF_TAG" ]; then
  DF_TAG="$(printf '%s' "$DF_SPEC" | sed -nE "s/.*'([^']+)'.*/\1/p" | sed -E 's#.*/##')"
  [ -z "$DF_TAG" ] && DF_TAG="$TS_NAME"
fi

print_banner "$TIER" REVERSIBLE "add datafile to $TS_NAME"
require_dry_run "$@"

# Build the SQLcl payload: DEFINE the bind-like vars, then run the script.
build_payload() {
  cat <<EOF
DEFINE TS_NAME = "$TS_NAME"
DEFINE DF_SPEC = $DF_SPEC
DEFINE DF_TAG  = "$DF_TAG"
@$SQL_DIR/add_datafile.sql
EOF
}

# Precheck: connection reachable + tablespace exists and is smallfile/permanent.
if ! precheck "$SKILL" "$TASK" "$TIER" "dba_ai_conn reachable + $TS_NAME is smallfile permanent" \
     -- bash -c "connect_db '$SKILL' '$TASK' \"SELECT 1 FROM dba_tablespaces WHERE tablespace_name=UPPER('$TS_NAME') AND contents='PERMANENT' AND bigfile='NO';\" | grep -q 1"; then
  exit "$EX_PRECHECK"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  cat >&2 <<EOF
[dry-run] Would add a datafile to tablespace $TS_NAME via SQLcl (dba_ai_conn):
  ALTER TABLESPACE "$TS_NAME" ADD DATAFILE $DF_SPEC ;
  (idempotency tag: $DF_TAG)
Pass --execute to perform the change.
EOF
  log_event "$SKILL" "$TASK" "$TIER" true noop tablespace="$TS_NAME" tag="$DF_TAG" -- "preview only; --execute to add datafile"
  exit "$EX_OK"
fi

# --execute: run the DDL in-DB.
log_event "$SKILL" "$TASK" "$TIER" false ok tablespace="$TS_NAME" tag="$DF_TAG" -- "adding datafile"
set +e
OUT="$(connect_db "$SKILL" "$TASK" "$(build_payload)")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" -- "add datafile failed"
  exit "$rc"
fi

if printf '%s\n' "$OUT" | grep -qi '^NOOP:'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop tablespace="$TS_NAME" tag="$DF_TAG" -- "datafile already present; idempotent no-op"
  exit "$EX_OK"
fi

# Postcheck: the new file (by tag) must now be present in the tablespace.
if ! postcheck "$SKILL" "$TASK" "$TIER" "datafile with tag $DF_TAG present in $TS_NAME" \
     -- bash -c "connect_db '$SKILL' '$TASK' \"SELECT COUNT(*) FROM dba_data_files WHERE tablespace_name=UPPER('$TS_NAME') AND INSTR(UPPER(file_name),UPPER('$DF_TAG'))>0;\" | grep -Eq '[1-9]'"; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok tablespace="$TS_NAME" tag="$DF_TAG" -- "datafile added"
exit "$EX_OK"
