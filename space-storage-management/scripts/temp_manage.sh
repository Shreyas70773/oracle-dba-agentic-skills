#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; addfile/autoextend/shrink/setdefault=T2 (--dry-run default ; --execute)
#
# temp_manage.sh - Temporary tablespace management via the SQLcl saved connection
# dba_ai_conn (wallet). In-DB DDL lives in sql/temp_manage.sql; this wrapper validates
# inputs, enforces the dry-run default, prechecks (temp TS exists), runs the DDL, postchecks.
#
# Operations (--op):
#   info        (T1, OBSERVE)   report the temp tablespace's files / default. Read-only.
#   addfile     (T2)            ALTER TABLESPACE tt ADD TEMPFILE <spec>   (idempotent via --tag)
#   autoextend  (T2)            ALTER DATABASE TEMPFILE <id> AUTOEXTEND ON NEXT.. MAXSIZE..
#   shrink      (T2)            ALTER TABLESPACE tt SHRINK SPACE KEEP <n>  (reclaims UNUSED temp; reversible)
#   setdefault  (T2)            ALTER DATABASE DEFAULT TEMPORARY TABLESPACE tt (idempotent)
#
# SAFETY: never DROPs a tempfile/tablespace (structural -> references/runbooks.md#drop-tempfile, T3).
# SHRINK only releases unused temp extents (temp re-extends on demand). --dry-run is the default.
#
# Args:
#   --name NAME              temporary tablespace name (required; must exist & be TEMPORARY)
#   --op   OP                info|addfile|autoextend|shrink|setdefault (default info)
#   --tempfile-spec "SPEC"   tempfile clause WITHOUT leading TEMPFILE keyword (addfile only)
#                            e.g.  "'+TEMP' SIZE 4G AUTOEXTEND ON NEXT 256M MAXSIZE 32G"
#   --tag TAG                unique substring of the intended file to detect "already added" (addfile)
#   --file-id N              tempfile file_id (autoextend only)
#   --next INC               autoextend increment, e.g. 256M (autoextend only)
#   --max  MAX               autoextend maxsize, e.g. 32G|UNLIMITED (autoextend only)
#   --keep SIZE              SHRINK floor to retain, e.g. 1G (shrink only)
#   --execute | --dry-run
#
# Secrets: wallet only; storage paths are not secrets. Stable across Oracle 19c & 23ai EE.
# Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck, 8 secret.

set -euo pipefail

SKILL="storage"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#drop-tempfile"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

TT_NAME=""; TT_OP="info"; TF_SPEC=""; TF_TAG=""; TF_ID=""; AE_NEXT=""; AE_MAX=""; SHRINK_KEEP=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)          TT_NAME="${2:?--name needs a value}"; shift 2 ;;
    --op)            TT_OP="${2:?--op needs a value}"; shift 2 ;;
    --tempfile-spec) TF_SPEC="${2:?--tempfile-spec needs a value}"; shift 2 ;;
    --tag)           TF_TAG="${2:?--tag needs a value}"; shift 2 ;;
    --file-id)       TF_ID="${2:?--file-id needs a value}"; shift 2 ;;
    --next)          AE_NEXT="${2:?--next needs a value}"; shift 2 ;;
    --max)           AE_MAX="${2:?--max needs a value}"; shift 2 ;;
    --keep)          SHRINK_KEEP="${2:?--keep needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TT_OP="$(printf '%s' "$TT_OP" | tr '[:upper:]' '[:lower:]')"
case "$TT_OP" in info|addfile|autoextend|shrink|setdefault) : ;;
  *) echo "ERROR: --op must be info|addfile|autoextend|shrink|setdefault" >&2; exit "$EX_USAGE" ;; esac

# ---- validate identifier ----
if [ -z "$TT_NAME" ]; then
  echo "ERROR: --name (temporary tablespace) is required." >&2
  log_event "$SKILL" "temp-manage" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$TT_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
  echo "ERROR: --name '$TT_NAME' is not a valid tablespace identifier." >&2
  log_event "$SKILL" "temp-manage" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid tablespace name"
  exit "$EX_USAGE"
fi

valid_size() { printf '%s' "$1" | grep -Eqi '^[0-9]+[KMGT]$'; }
valid_size_unl() { [ "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" = "UNLIMITED" ] || valid_size "$1"; }

# ---- op-specific validation ----
case "$TT_OP" in
  addfile)
    if [ -z "$TF_SPEC" ]; then
      echo "ERROR: --op addfile needs --tempfile-spec (e.g. \"'+TEMP' SIZE 4G AUTOEXTEND ON NEXT 256M MAXSIZE 32G\")." >&2
      log_event "$SKILL" "temp-manage" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --tempfile-spec"; exit "$EX_USAGE"
    fi
    if ! _odb_assert_no_plaintext_secret "$TF_SPEC" "$TF_TAG"; then
      log_event "$SKILL" "temp-manage" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext secret in tempfile spec"; exit "$EX_SECRET"
    fi ;;
  autoextend)
    case "$TF_ID" in ''|*[!0-9]*) echo "ERROR: --op autoextend needs numeric --file-id." >&2; exit "$EX_USAGE" ;; esac
    if ! valid_size "$AE_NEXT" || ! valid_size_unl "$AE_MAX"; then
      echo "ERROR: --op autoextend needs --next (e.g. 256M) and --max (e.g. 32G|UNLIMITED)." >&2; exit "$EX_USAGE"
    fi ;;
  shrink)
    if ! valid_size "$SHRINK_KEEP"; then
      echo "ERROR: --op shrink needs --keep SIZE (e.g. 1G)." >&2; exit "$EX_USAGE"
    fi ;;
esac

# Banner + tier
if [ "$TT_OP" = info ]; then TIER="T1"; print_banner "$TIER" "OBSERVE" "temp tablespace info (read-only)";
else TIER="T2"; print_banner "$TIER" "REVERSIBLE" "temp $TT_OP ; --dry-run default ; --execute to act"; fi
require_dry_run "${ORIG_ARGS[@]}"

TT_OP_U="$(printf '%s' "$TT_OP" | tr '[:lower:]' '[:upper:]')"
TT_NAME_U="$(printf '%s' "$TT_NAME" | tr '[:lower:]' '[:upper:]')"
build_defines() {
  cat <<EOF
DEFINE TT_NAME=$TT_NAME
DEFINE TT_OP=$1
DEFINE TF_SPEC=${TF_SPEC:-}
DEFINE TF_TAG=${TF_TAG:-}
DEFINE TF_ID=${TF_ID:-0}
DEFINE AE_NEXT=${AE_NEXT:-256M}
DEFINE AE_MAX=${AE_MAX:-UNLIMITED}
DEFINE SHRINK_KEEP=${SHRINK_KEEP:-1G}
@$SQL_DIR/temp_manage.sql
EOF
}

# ---- precheck: connection reachable + temp tablespace exists (anchored exact match) ----
tt_precheck() {
  connect_db "$SKILL" "temp-manage" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL temp_ts=' || tablespace_name FROM dba_tablespaces
 WHERE tablespace_name=UPPER('$TT_NAME') AND contents='TEMPORARY';" \
    | grep -q "KEYVAL temp_ts=$TT_NAME_U\$"
}
if ! precheck "$SKILL" "temp-manage" "$TIER" "temp tablespace $TT_NAME exists" -- tt_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- INFO (read-only): runs now, even in dry-run ----
if [ "$TT_OP" = info ]; then
  connect_db "$SKILL" "temp-manage" "$(build_defines INFO)"
  log_event "$SKILL" "temp-manage" T1 "$ODB_DRY_RUN" ok name="$TT_NAME" -- "temp info reported"
  exit "$EX_OK"
fi

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $TT_OP on temp tablespace '$TT_NAME' via SQLcl (dba_ai_conn) -----" >&2
  case "$TT_OP" in
    addfile)    echo "  ALTER TABLESPACE \"$TT_NAME\" ADD TEMPFILE $TF_SPEC (idempotent via tag '${TF_TAG:-none}')" >&2 ;;
    autoextend) echo "  ALTER DATABASE TEMPFILE <id=$TF_ID> AUTOEXTEND ON NEXT $AE_NEXT MAXSIZE $AE_MAX" >&2 ;;
    shrink)     echo "  ALTER TABLESPACE \"$TT_NAME\" SHRINK SPACE KEEP $SHRINK_KEEP (reclaims UNUSED temp; reversible)" >&2 ;;
    setdefault) echo "  ALTER DATABASE DEFAULT TEMPORARY TABLESPACE \"$TT_NAME\" (idempotent)" >&2 ;;
  esac
  echo "  (DROP of a tempfile/tablespace is NOT done here; that is T3 — see $RUNBOOK.)" >&2
  log_event "$SKILL" "temp-manage" "$TIER" true noop name="$TT_NAME" op="$TT_OP" -- "preview only; --execute to act"
  exit "$EX_OK"
fi

# ---- act ----
log_event "$SKILL" "temp-manage" "$TIER" false ok name="$TT_NAME" op="$TT_OP" -- "applying $TT_OP"
set +e
OUT="$(connect_db "$SKILL" "temp-manage" "$(build_defines "$TT_OP_U")")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "temp-manage" "$TIER" false fail code="$rc" name="$TT_NAME" op="$TT_OP" -- "$TT_OP failed"
  exit "$rc"
fi
if printf '%s\n' "$OUT" | grep -qi '^NOOP:'; then
  log_event "$SKILL" "temp-manage" "$TIER" false noop name="$TT_NAME" op="$TT_OP" -- "already at target; idempotent no-op"
  exit "$EX_OK"
fi

# ---- postcheck ----
case "$TT_OP" in
  setdefault)
    tt_post() { connect_db "$SKILL" "temp-manage" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL default_temp_ts=' || property_value FROM database_properties
 WHERE property_name='DEFAULT_TEMP_TABLESPACE';" | grep -q "KEYVAL default_temp_ts=$TT_NAME_U\$"; }
    POST_DESC="$TT_NAME is the default temporary tablespace" ;;
  *)
    tt_post() { connect_db "$SKILL" "temp-manage" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL tempfiles=' || TO_CHAR(COUNT(*)) FROM dba_temp_files
 WHERE tablespace_name=UPPER('$TT_NAME');" | grep -Eq 'KEYVAL tempfiles=[1-9][0-9]*'; }
    POST_DESC="temp tablespace $TT_NAME has >=1 tempfile" ;;
esac
if ! postcheck "$SKILL" "temp-manage" "$TIER" "$POST_DESC" -- tt_post; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "temp-manage" "$TIER" false "temp_${TT_OP}" 1
log_event "$SKILL" "temp-manage" "$TIER" false ok name="$TT_NAME" op="$TT_OP" -- "temp $TT_OP applied and verified"
exit "$EX_OK"
