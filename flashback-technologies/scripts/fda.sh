#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | status=T1 read-only ; setup=T2 (--dry-run default ; --execute to act)
#
# Flashback Data Archive (FDA, "Total Recall") = long-term, secure, automatic row history
# beyond UNDO retention. Setup is additive and reversible (you can DISABLE archiving on a
# table or DROP the archive), so it is T2: --dry-run default, --execute to act. Enabling
# archiving does NOT rewrite existing data — history capture begins going forward.
#
# Subcommands:
#   status                                   (T1, OBSERVE) report archives, backing tablespaces,
#                                            archive-enabled tables, default archive. Read-only.
#   setup --name FDA --tbs TBS               (T2, REVERSIBLE) ensure a flashback archive exists
#         --retain DAYS [--quota MB]          (CREATE or ALTER retention idempotently) and,
#         [--default]                         optionally, enable archiving on a table.
#         [--owner SCHEMA --table TABLE]
#         [--execute]
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. The connection user needs FLASHBACK ARCHIVE ADMINISTER (or
# equivalent) to create/alter archives — granted out of band per site policy.
#
# Usage:
#   fda.sh status
#   fda.sh setup --name FBA_7Y --tbs FDA_TBS --retain 2555 --quota 10240 --default [--execute]
#   fda.sh setup --name FBA_7Y --tbs FDA_TBS --retain 2555 --owner HR --table EMPLOYEES [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  status|setup) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected status|setup)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
FDA_NAME="" FDA_TBS="" FDA_RETAIN="" FDA_QUOTA="0" FDA_DEFAULT="no" FDA_OWNER="NONE" FDA_TABLE="NONE"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)    FDA_NAME="${2:?}"; shift 2 ;;
    --tbs)     FDA_TBS="${2:?}"; shift 2 ;;
    --retain)  FDA_RETAIN="${2:?}"; shift 2 ;;
    --quota)   FDA_QUOTA="${2:?}"; shift 2 ;;
    --default) FDA_DEFAULT="yes"; shift ;;
    --owner)   FDA_OWNER="${2:?}"; shift 2 ;;
    --table)   FDA_TABLE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; }
valid_num()   { printf '%s' "$1" | grep -Eq '^[0-9]+$'; }

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "fda-$SUBCMD" T1 false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ============================ STATUS (T1) ==================================
if [ "$SUBCMD" = "status" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "report flashback data archive configuration (read-only)"
  if ! connect_db "$SKILL" "fda-status" "@$SQL_DIR/fda_status.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "fda-status" "$TIER" false ok -- "FDA status reported"
  exit "$EX_OK"
fi

# ============================ SETUP (T2) ===================================
TIER="T2"
TASK="fda-setup"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "ensure flashback data archive + (optional) enable on a table ; --dry-run default ; --execute to act"

# Validate required args + types.
if [ -z "$FDA_NAME" ] || [ -z "$FDA_TBS" ] || [ -z "$FDA_RETAIN" ]; then
  echo "ERROR: setup requires --name, --tbs and --retain." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --name/--tbs/--retain"
  exit "$EX_USAGE"
fi
if ! valid_ident "$FDA_NAME" || ! valid_ident "$FDA_TBS"; then
  echo "ERROR: --name/--tbs must be valid Oracle identifiers." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --name/--tbs"
  exit "$EX_USAGE"
fi
if ! valid_num "$FDA_RETAIN" || ! valid_num "$FDA_QUOTA"; then
  echo "ERROR: --retain and --quota must be integers (days / MB)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "non-numeric --retain/--quota"
  exit "$EX_USAGE"
fi
if [ "$FDA_OWNER" != "NONE" ] || [ "$FDA_TABLE" != "NONE" ]; then
  if [ "$FDA_OWNER" = "NONE" ] || [ "$FDA_TABLE" = "NONE" ]; then
    echo "ERROR: enabling on a table needs BOTH --owner and --table." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "owner/table must be paired"
    exit "$EX_USAGE"
  fi
  if ! valid_ident "$FDA_OWNER" || ! valid_ident "$FDA_TABLE"; then
    echo "ERROR: --owner/--table must be valid Oracle identifiers." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --owner/--table"
    exit "$EX_USAGE"
  fi
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would ensure FLASHBACK ARCHIVE \"$FDA_NAME\" on tablespace \"$FDA_TBS\" -----" >&2
  echo "    retention=${FDA_RETAIN}d quota=${FDA_QUOTA}MB default=$FDA_DEFAULT" >&2
  if [ "$FDA_OWNER" != "NONE" ]; then
    echo "    and would enable archiving on $FDA_OWNER.$FDA_TABLE" >&2
  fi
  echo "(idempotent: existing archive -> ALTER retention if needed; already-archived table -> no-op)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop fda="$FDA_NAME" tbs="$FDA_TBS" -- "dry-run preview; --execute to set up FDA"
  exit "$EX_OK"
fi

# Precheck: target tablespace exists (FDA needs somewhere to store history).
fda_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_tablespaces WHERE tablespace_name=UPPER('$FDA_TBS');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "tablespace $FDA_TBS exists" -- fda_precheck; then
  exit "$EX_PRECHECK"
fi

DEFINES="DEFINE FDA_NAME=$FDA_NAME
DEFINE FDA_TBS=$FDA_TBS
DEFINE FDA_QUOTA=$FDA_QUOTA
DEFINE FDA_RETAIN=$FDA_RETAIN
DEFINE FDA_OWNER=$FDA_OWNER
DEFINE FDA_TABLE=$FDA_TABLE
DEFINE FDA_DEFAULT=$FDA_DEFAULT
@$SQL_DIR/fda_setup.sql"
if ! connect_db "$SKILL" "$TASK" "$DEFINES"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" fda="$FDA_NAME" -- "FDA setup failed"
  exit "$EX_GENERAL"
fi

# Postcheck: the archive now exists.
fda_postcheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT COUNT(*) c FROM dba_flashback_archive WHERE flashback_archive_name=UPPER('$FDA_NAME');" \
    | grep -Eq '(^| )[1-9][0-9]*( |$)'
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "flashback archive $FDA_NAME exists" -- fda_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok fda="$FDA_NAME" tbs="$FDA_TBS" retain="$FDA_RETAIN" -- "flashback data archive ensured"
exit "$EX_OK"
