#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | list=T1 read-only ; create/drop=T2 (--dry-run default ; --execute to act)
#
# Database link management for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# In-DB work runs through the SQLcl MCP-saved connection dba_ai_conn (wallet). mechanism: sqlcl-mcp.
#
# Subcommands:
#   list                          (T1) list visible database links. Read-only.
#   create --name NAME --tns ALIAS [--public] [--mode CONNECTED|CURRENT|NAMED] [--user U]
#                                 (T2) create a link. Idempotent: existing name -> no-op.
#   drop   --name NAME [--public] (T2) drop a link. Idempotent: missing -> no-op.
#
# *** AUTOMATION IS PARTIAL BY DESIGN ***
#   This wrapper automates CONNECTED-user and CURRENT_USER links, and NAMED (fixed-user)
#   links ONLY when the remote password lives in the Oracle Wallet / external password
#   store keyed to the --tns alias. It NEVER accepts a remote password on argv/env/file.
#   A NAMED link that needs an inline IDENTIFIED BY <pwd> is a T3 action: see
#   references/runbooks.md#dblink-fixed-user-password (operator supplies it interactively
#   under an approval token). That is why automation for this task is "Partial".
#
# Secrets: wallet only. No SYSDBA, no plaintext.
#
# Usage:
#   dblink.sh list
#   dblink.sh create --name SALES_RPT_LINK --tns SALESDB --mode CONNECTED [--execute]
#   dblink.sh create --name SALES_RPT_LINK --tns SALESDB --mode NAMED --user RPT_READER [--execute]
#   dblink.sh drop   --name SALES_RPT_LINK [--public] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  list|create|drop) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected list|create|drop)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
DBL_NAME="" ; DBL_TNS="" ; DBL_PUBLIC="N" ; DBL_MODE="CONNECTED" ; DBL_USER=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)   DBL_NAME="${2:?}"; shift 2 ;;
    --tns)    DBL_TNS="${2:?}"; shift 2 ;;
    --public) DBL_PUBLIC="Y"; shift ;;
    --mode)   DBL_MODE="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --user)   DBL_USER="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Reject plaintext creds in any field (wallet only).
for f in "$DBL_TNS" "$DBL_USER"; do
  case "$f" in
    */*@*|*password=*|*PASSWORD=*|*"identified by "*|*"IDENTIFIED BY "*)
      echo "ERROR: credential-looking value rejected; remote secrets come from the wallet." >&2
      log_event "$SKILL" "dblink-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext credential rejected"
      exit "$EX_SECRET" ;;
  esac
done

validate_name() {
  if [ -z "$DBL_NAME" ]; then
    echo "ERROR: --name is required." >&2
    log_event "$SKILL" "dblink-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --name"
    exit "$EX_USAGE"
  fi
  if ! printf '%s' "$DBL_NAME" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]{0,127}$'; then
    echo "ERROR: --name '$DBL_NAME' is not a valid link identifier." >&2
    log_event "$SKILL" "dblink-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "invalid link name"
    exit "$EX_USAGE"
  fi
}

# ============================ LIST (T1) ====================================
if [ "$SUBCMD" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "list database links (read-only)"
  if ! connect_db "$SKILL" "dblink-list" \
    "COLUMN owner FORMAT A20
COLUMN db_link FORMAT A30
COLUMN username FORMAT A20
COLUMN host FORMAT A40
SELECT owner, db_link, username, host, created FROM dba_db_links ORDER BY owner, db_link;"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "dblink-list" "$TIER" false ok -- "database links listed"
  exit "$EX_OK"
fi

# ============================ CREATE / DROP (T2) ===========================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"
validate_name
case "$DBL_MODE" in CONNECTED|CURRENT|NAMED) : ;; *) echo "ERROR: --mode must be CONNECTED|CURRENT|NAMED." >&2; exit "$EX_USAGE" ;; esac

if [ "$SUBCMD" = "create" ]; then
  TASK="dblink-create"
  print_banner "$TIER" "REVERSIBLE" "create database link ; --dry-run default ; --execute to act"
  if [ -z "$DBL_TNS" ]; then
    echo "ERROR: --tns (USING alias / EZConnect) is required for create." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --tns"
    exit "$EX_USAGE"
  fi
  if [ "$DBL_MODE" = "NAMED" ] && [ -z "$DBL_USER" ]; then
    echo "ERROR: --mode NAMED requires --user (remote password resolved from wallet via --tns alias)." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "NAMED without --user"
    exit "$EX_USAGE"
  fi
  if [ "$DBL_MODE" = "NAMED" ]; then
    echo "NOTE: NAMED link '$DBL_NAME' will use the wallet credential stored against TNS alias" >&2
    echo "      '$DBL_TNS' for remote user '$DBL_USER'. No IDENTIFIED BY is emitted. If the" >&2
    echo "      remote schema requires an inline password, STOP and use the T3 runbook" >&2
    echo "      (references/runbooks.md#dblink-fixed-user-password)." >&2
  fi

  if [ "$ODB_DRY_RUN" = true ]; then
    PUBKW=""; [ "$DBL_PUBLIC" = "Y" ] && PUBKW="PUBLIC "
    case "$DBL_MODE" in
      CURRENT) CC=" CONNECT TO CURRENT_USER" ;;
      NAMED)   CC=" CONNECT TO $DBL_USER /* password from wallet via $DBL_TNS */" ;;
      *)       CC="" ;;
    esac
    echo "----- [dry-run] would run: CREATE ${PUBKW}DATABASE LINK $DBL_NAME${CC} USING '$DBL_TNS' -----" >&2
    echo "(idempotent: if a link of this name+scope exists, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$DBL_NAME" mode="$DBL_MODE" public="$DBL_PUBLIC" -- "dry-run preview; --execute to create link"
    exit "$EX_OK"
  fi

  if ! connect_db "$SKILL" "$TASK" "DEFINE DBL_NAME=$DBL_NAME
DEFINE DBL_PUBLIC=$DBL_PUBLIC
DEFINE DBL_USER=$DBL_USER
DEFINE DBL_TNS=$DBL_TNS
DEFINE DBL_MODE=$DBL_MODE
@$SQL_DIR/dblink_create.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$DBL_NAME" -- "create link failed"
    exit "$EX_GENERAL"
  fi

  dblink_postcheck() {
    connect_db "$SKILL" "$TASK" "SELECT db_link FROM dba_db_links WHERE db_link=UPPER('$DBL_NAME');" \
      | grep -qi "$DBL_NAME"
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "link $DBL_NAME exists" -- dblink_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok name="$DBL_NAME" mode="$DBL_MODE" public="$DBL_PUBLIC" -- "database link ensured"
  exit "$EX_OK"
fi

if [ "$SUBCMD" = "drop" ]; then
  TASK="dblink-drop"
  print_banner "$TIER" "REVERSIBLE" "drop database link ; --dry-run default ; --execute to act"
  if [ "$ODB_DRY_RUN" = true ]; then
    PUBKW=""; [ "$DBL_PUBLIC" = "Y" ] && PUBKW="PUBLIC "
    echo "----- [dry-run] would run: DROP ${PUBKW}DATABASE LINK $DBL_NAME -----" >&2
    echo "(idempotent: if it does not exist, the action is a no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$DBL_NAME" public="$DBL_PUBLIC" -- "dry-run preview; --execute to drop link"
    exit "$EX_OK"
  fi
  if ! connect_db "$SKILL" "$TASK" "DEFINE DBL_NAME=$DBL_NAME
DEFINE DBL_PUBLIC=$DBL_PUBLIC
@$SQL_DIR/dblink_drop.sql"; then
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$DBL_NAME" -- "drop link failed"
    exit "$EX_GENERAL"
  fi
  dblink_drop_postcheck() {
    connect_db "$SKILL" "$TASK" "SELECT COUNT(*) c FROM dba_db_links WHERE db_link=UPPER('$DBL_NAME');" \
      | grep -Eq '(^| )0( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "link $DBL_NAME removed" -- dblink_drop_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok name="$DBL_NAME" public="$DBL_PUBLIC" -- "database link dropped"
  exit "$EX_OK"
fi
