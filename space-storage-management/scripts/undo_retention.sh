#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | info=T1 read-only ; setretention/guarantee/noguarantee/autoextend=T2 (--dry-run default ; --execute)
#
# undo_retention.sh - Undo tablespace sizing / retention tuning via the SQLcl saved
# connection dba_ai_conn (wallet). In-DB DDL lives in sql/undo_retention.sql; this wrapper
# validates inputs, enforces the dry-run default, prechecks (active undo TS), runs the DDL,
# postchecks, and PRINTS the previous value so the change is easy to roll back.
#
# Operations (--op):
#   info          (T1, OBSERVE)  current retention, tuned retention, ORA-01555 count. Read-only.
#   setretention  (T2)           ALTER SYSTEM SET undo_retention=<sec> SCOPE=BOTH|SPFILE|MEMORY (idempotent)
#   guarantee     (T2)           ALTER TABLESPACE <undo> RETENTION GUARANTEE   (idempotent)
#   noguarantee   (T2)           ALTER TABLESPACE <undo> RETENTION NOGUARANTEE (idempotent)
#   autoextend    (T2)           ALTER DATABASE DATAFILE <undo file> AUTOEXTEND ON NEXT.. MAXSIZE..
#
# SAFETY: this wrapper only TUNES retention + GROWS the existing undo files. Creating a new
# undo tablespace and switching undo_tablespace then dropping the old one is structural ->
# references/runbooks.md#undo-tablespace-switch (T3). --dry-run is the default.
# ROLLBACK: the previous undo_retention / RETENTION setting is printed before acting; reverse
# with the same --op and the printed prior value (or the runbook for a switch).
#
# Args:
#   --op OP                  info|setretention|guarantee|noguarantee|autoextend (default info)
#   --retention SECONDS      target undo_retention in seconds (setretention only; e.g. 3600)
#   --scope SCOPE            BOTH|SPFILE|MEMORY (setretention; default BOTH)
#   --file-id N              undo datafile file_id (autoextend only)
#   --next INC               autoextend increment, e.g. 256M (autoextend only)
#   --max  MAX               autoextend maxsize, e.g. 32G|UNLIMITED (autoextend only)
#   --execute | --dry-run
#
# Secrets: wallet only. ALTER SYSTEM is instance-wide; SPFILE persistence with SCOPE=BOTH/SPFILE.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck.

set -euo pipefail

SKILL="storage"
TASK="undo-retention"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
RUNBOOK="references/runbooks.md#undo-tablespace-switch"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

UN_OP="info"; UN_RETENTION=""; UN_SCOPE="BOTH"; UN_FILE_ID=""; AE_NEXT=""; AE_MAX=""
ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --op)        UN_OP="${2:?--op needs a value}"; shift 2 ;;
    --retention) UN_RETENTION="${2:?--retention needs a value}"; shift 2 ;;
    --scope)     UN_SCOPE="${2:?--scope needs a value}"; shift 2 ;;
    --file-id)   UN_FILE_ID="${2:?--file-id needs a value}"; shift 2 ;;
    --next)      AE_NEXT="${2:?--next needs a value}"; shift 2 ;;
    --max)       AE_MAX="${2:?--max needs a value}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

UN_OP="$(printf '%s' "$UN_OP" | tr '[:upper:]' '[:lower:]')"
case "$UN_OP" in info|setretention|guarantee|noguarantee|autoextend) : ;;
  *) echo "ERROR: --op must be info|setretention|guarantee|noguarantee|autoextend" >&2; exit "$EX_USAGE" ;; esac

UN_SCOPE="$(printf '%s' "$UN_SCOPE" | tr '[:lower:]' '[:upper:]')"
case "$UN_SCOPE" in BOTH|SPFILE|MEMORY) : ;; *) echo "ERROR: --scope must be BOTH|SPFILE|MEMORY" >&2; exit "$EX_USAGE" ;; esac

valid_size() { printf '%s' "$1" | grep -Eqi '^[0-9]+[KMGT]$'; }
valid_size_unl() { [ "$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')" = "UNLIMITED" ] || valid_size "$1"; }

case "$UN_OP" in
  setretention)
    case "$UN_RETENTION" in ''|*[!0-9]*) echo "ERROR: --op setretention needs numeric --retention (seconds)." >&2; exit "$EX_USAGE" ;; esac ;;
  autoextend)
    case "$UN_FILE_ID" in ''|*[!0-9]*) echo "ERROR: --op autoextend needs numeric --file-id." >&2; exit "$EX_USAGE" ;; esac
    if ! valid_size "$AE_NEXT" || ! valid_size_unl "$AE_MAX"; then
      echo "ERROR: --op autoextend needs --next (e.g. 256M) and --max (e.g. 32G|UNLIMITED)." >&2; exit "$EX_USAGE"
    fi ;;
esac

# Banner + tier
if [ "$UN_OP" = info ]; then TIER="T1"; print_banner "$TIER" "OBSERVE" "undo retention/sizing info (read-only)";
else TIER="T2"; print_banner "$TIER" "REVERSIBLE" "undo $UN_OP ; --dry-run default ; --execute to act"; fi
require_dry_run "${ORIG_ARGS[@]}"

UN_OP_U="$(printf '%s' "$UN_OP" | tr '[:lower:]' '[:upper:]')"
build_defines() {
  cat <<EOF
DEFINE UN_OP=$1
DEFINE UN_RETENTION=${UN_RETENTION:-0}
DEFINE UN_SCOPE=$UN_SCOPE
DEFINE UN_FILE_ID=${UN_FILE_ID:-0}
DEFINE AE_NEXT=${AE_NEXT:-256M}
DEFINE AE_MAX=${AE_MAX:-UNLIMITED}
@$SQL_DIR/undo_retention.sql
EOF
}

# ---- precheck: connection reachable + an active undo tablespace exists ----
un_precheck() {
  connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL undo_ts=' || value FROM v\$parameter WHERE name='undo_tablespace' AND value IS NOT NULL;" \
    | grep -Eq 'KEYVAL undo_ts=[A-Za-z]'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "active undo_tablespace present" -- un_precheck; then
  exit "$EX_PRECHECK"
fi

# ---- INFO (read-only): runs now, even in dry-run ----
if [ "$UN_OP" = info ]; then
  connect_db "$SKILL" "$TASK" "$(build_defines INFO)"
  log_event "$SKILL" "$TASK" T1 "$ODB_DRY_RUN" ok -- "undo info reported"
  exit "$EX_OK"
fi

# ---- capture the current value for rollback (printed to the operator) ----
PRIOR="$(connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL prior_undo_retention=' || value FROM v\$parameter WHERE name='undo_retention';
SELECT 'KEYVAL prior_retention=' || retention FROM dba_tablespaces WHERE contents='UNDO' AND ROWNUM=1;" 2>/dev/null || true)"
echo "ROLLBACK INFO (current values before change):" >&2
printf '%s\n' "$PRIOR" | grep -E 'KEYVAL prior_' >&2 || true

# ---- dry-run preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would $UN_OP on the active undo tablespace via SQLcl (dba_ai_conn) -----" >&2
  case "$UN_OP" in
    setretention) echo "  ALTER SYSTEM SET undo_retention=$UN_RETENTION SCOPE=$UN_SCOPE (idempotent if unchanged)" >&2 ;;
    guarantee)    echo "  ALTER TABLESPACE <undo> RETENTION GUARANTEE (idempotent)" >&2 ;;
    noguarantee)  echo "  ALTER TABLESPACE <undo> RETENTION NOGUARANTEE (idempotent)" >&2 ;;
    autoextend)   echo "  ALTER DATABASE DATAFILE <undo id=$UN_FILE_ID> AUTOEXTEND ON NEXT $AE_NEXT MAXSIZE $AE_MAX" >&2 ;;
  esac
  echo "  (Switching/replacing the undo tablespace is NOT done here; that is T3 — see $RUNBOOK.)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop op="$UN_OP" scope="$UN_SCOPE" -- "preview only; --execute to act"
  exit "$EX_OK"
fi

# ---- act ----
log_event "$SKILL" "$TASK" "$TIER" false ok op="$UN_OP" scope="$UN_SCOPE" -- "applying $UN_OP"
set +e
OUT="$(connect_db "$SKILL" "$TASK" "$(build_defines "$UN_OP_U")")"
rc=$?
set -e
printf '%s\n' "$OUT"
if [ "$rc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$rc" op="$UN_OP" -- "$UN_OP failed"
  exit "$rc"
fi
if printf '%s\n' "$OUT" | grep -qi '^NOOP:'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop op="$UN_OP" -- "already at target; idempotent no-op"
  exit "$EX_OK"
fi

# ---- postcheck ----
case "$UN_OP" in
  setretention)
    un_post() { connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL undo_retention_sec=' || value FROM v\$parameter WHERE name='undo_retention';" \
      | grep -q "KEYVAL undo_retention_sec=$UN_RETENTION\$"; }
    POST_DESC="undo_retention now $UN_RETENTION" ;;
  guarantee|noguarantee)
    WANT="$(printf '%s' "$UN_OP" | tr '[:lower:]' '[:upper:]')"
    un_post() { connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL undo_guarantee=' || retention FROM dba_tablespaces WHERE contents='UNDO' AND ROWNUM=1;" \
      | grep -q "KEYVAL undo_guarantee=$WANT\$"; }
    POST_DESC="undo retention is $UN_OP" ;;
  autoextend)
    un_post() { connect_db "$SKILL" "$TASK" "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT 'KEYVAL undo_ae=' || autoextensible FROM dba_data_files WHERE file_id=$UN_FILE_ID;" \
      | grep -q "KEYVAL undo_ae=YES\$"; }
    POST_DESC="autoextend ON for undo file $UN_FILE_ID" ;;
esac
if ! postcheck "$SKILL" "$TASK" "$TIER" "$POST_DESC" -- un_post; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false "undo_${UN_OP}" 1
log_event "$SKILL" "$TASK" "$TIER" false ok op="$UN_OP" scope="$UN_SCOPE" -- "undo $UN_OP applied and verified"
exit "$EX_OK"
