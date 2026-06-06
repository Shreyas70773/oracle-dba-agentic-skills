#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | report=T1 read-only ; backout=T2 (--dry-run default ; --execute to act)
#
# Flashback Transaction = back out one (or a dependent chain of) COMMITTED transaction(s) by
# generating and applying compensating DML (DBMS_FLASHBACK.TRANSACTION_BACKOUT), WITHOUT
# rewinding the whole database. Because each call is its own SQLcl session, the default
# (no --commit) runs the backout, prints the txn-state report, then ROLLS IT BACK — a true
# what-if that persists nothing (fully reversible). --commit COMMITS it in the same session.
# Hence T2: --dry-run default; --execute to run the preview; --execute --commit to persist.
#
# Subcommands:
#   report --xid XID                         (T1, OBSERVE) FLASHBACK_TRANSACTION_QUERY preview:
#                                            show what the txn did + the UNDO_SQL that would
#                                            reverse it, and whether supplemental logging is on.
#   backout --xid XID                        (T2, REVERSIBLE) TRANSACTION_BACKOUT.
#           [--option NOCASCADE|CASCADE|      Default NOCASCADE (refuse if dependents) = safest.
#                     NOCASCADE_FORCE|        Without --commit the backout is ROLLED BACK after
#                     NONCONFLICT_ONLY]       a preview report; add --commit to persist it.
#           [--commit] [--execute]
#
# In-DB work runs through the SQLcl saved connection dba_ai_conn (wallet). No SYSDBA,
# no plaintext credentials. REQUIRES minimal supplemental logging to be ON
# (ALTER DATABASE ADD SUPPLEMENTAL LOG DATA; + PRIMARY KEY COLUMNS) and the FLASHBACK +
# SELECT ANY TRANSACTION + EXECUTE ON DBMS_FLASHBACK privileges granted to dba_ai_conn.
# Enabling supplemental logging is a deliberate DBA action (see references/runbooks.md).
#
# Usage:
#   flashback_transaction.sh report  --xid 0A000C00B8030000
#   flashback_transaction.sh backout --xid 0A000C00B8030000 [--option NOCASCADE] [--commit] [--execute]
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="flashback"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; }

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  report|backout) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected report|backout)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
XID="" OPTION="NOCASCADE" DO_COMMIT="no"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --xid)     XID="${2:?}"; shift 2 ;;
    --option)  OPTION="${2:?}"; shift 2 ;;
    --commit)  DO_COMMIT="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help) usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# XID is a hex transaction id; validate strictly (blocks injection through HEXTORAW/XID_ARRAY).
valid_xid() { printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f]{8,32}$'; }
valid_option() { case "$1" in NOCASCADE|CASCADE|NOCASCADE_FORCE|NONCONFLICT_ONLY) return 0;; *) return 1;; esac; }

if [ -z "$XID" ] || ! valid_xid "$XID"; then
  echo "ERROR: --xid is required and must be a hex transaction id (e.g. 0A000C00B8030000)." >&2
  log_event "$SKILL" "fb-txn-$SUBCMD" T1 false fail code="$EX_USAGE" -- "missing/invalid --xid"
  exit "$EX_USAGE"
fi
if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "fb-txn-$SUBCMD" T1 false fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ============================ REPORT (T1) ==================================
if [ "$SUBCMD" = "report" ]; then
  TIER="T1"
  TASK="fb-txn-report"
  print_banner "$TIER" "OBSERVE" "preview transaction + UNDO_SQL before backout (read-only)"
  if ! connect_db "$SKILL" "$TASK" "DEFINE FB_XID=$XID
@$SQL_DIR/flashback_transaction_report.sql"; then
    exit "$EX_CONNECT"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok xid="$XID" -- "transaction report produced"
  exit "$EX_OK"
fi

# ============================ BACKOUT (T2) =================================
TIER="T2"
TASK="fb-txn"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "TRANSACTION_BACKOUT ; --dry-run default ; --execute to act"

if ! valid_option "$OPTION"; then
  echo "ERROR: --option must be NOCASCADE|CASCADE|NOCASCADE_FORCE|NONCONFLICT_ONLY." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid --option"
  exit "$EX_USAGE"
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would run: DBMS_FLASHBACK.TRANSACTION_BACKOUT(xid=$XID, option=$OPTION) -----" >&2
  echo "    commit-after-backout=$DO_COMMIT (default no => generate, report, then ROLLBACK; nothing persisted)" >&2
  echo "TIP: run 'flashback_transaction.sh report --xid $XID' first to review the UNDO_SQL." >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop xid="$XID" option="$OPTION" -- "dry-run preview; --execute to back out transaction"
  exit "$EX_OK"
fi

# Precheck: minimal supplemental logging must be ON (backout needs it).
fb_txn_precheck() {
  connect_db "$SKILL" "$TASK" \
    "SELECT supplemental_log_data_min FROM v\$database;" \
    | grep -Eqi '(YES|IMPLICIT)'
}
if ! precheck "$SKILL" "$TASK" "$TIER" "minimal supplemental logging enabled" -- fb_txn_precheck; then
  echo "HINT: enable deliberately, then retry: ALTER DATABASE ADD SUPPLEMENTAL LOG DATA;" >&2
  echo "      ALTER DATABASE ADD SUPPLEMENTAL LOG DATA (PRIMARY KEY) COLUMNS;" >&2
  echo "      See references/runbooks.md (supplemental-logging note)." >&2
  exit "$EX_PRECHECK"
fi

FB_COMMIT="no"; [ "$DO_COMMIT" = "yes" ] && FB_COMMIT="yes"
DEFINES="DEFINE FB_XID=$XID
DEFINE FB_OPT=$OPTION
DEFINE FB_COMMIT=$FB_COMMIT
@$SQL_DIR/flashback_transaction_backout.sql"
set +e
ACTION_OUT="$(connect_db "$SKILL" "$TASK" "$DEFINES")"
ACTION_RC=$?
set -e
printf '%s\n' "$ACTION_OUT"
if [ "$ACTION_RC" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" xid="$XID" option="$OPTION" -- "transaction backout failed"
  exit "$EX_GENERAL"
fi

# Idempotent NOOP path: nothing to back out (ORA-55504/55505). The SQL prints a NOOP marker
# and records no DBA_FLASHBACK_TXN_STATE row, so SKIP the row postcheck and exit 0 noop.
if printf '%s' "$ACTION_OUT" | grep -q 'NOOP:'; then
  log_event "$SKILL" "$TASK" "$TIER" false noop xid="$XID" option="$OPTION" -- "nothing to back out (already reversed / no effect)"
  exit "$EX_OK"
fi

# Postcheck only applies when we actually PERSISTED the backout (--commit). In the default
# preview path the SQL rolls the backout back, so the DBA_FLASHBACK_TXN_STATE row is gone by
# design and there is nothing durable to verify in a separate session.
if [ "$FB_COMMIT" = "yes" ]; then
  # Require COUNT >= 1 — a plain [0-9]+ also matches 0, a false positive. A committed
  # (non-noop) backout always leaves a row in DBA_FLASHBACK_TXN_STATE.
  fb_txn_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SELECT COUNT(*) c FROM dba_flashback_txn_state WHERE xid=HEXTORAW('$XID') OR dependent_xid=HEXTORAW('$XID');" \
      | grep -Eq '(^| )[1-9][0-9]*( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "backout state recorded for $XID" -- fb_txn_postcheck; then
    exit "$EX_POSTCHECK"
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok xid="$XID" option="$OPTION" committed=yes -- "transaction backed out and COMMITTED (persisted)"
else
  log_event "$SKILL" "$TASK" "$TIER" false ok xid="$XID" option="$OPTION" committed=no -- "backout generated and ROLLED BACK (preview; nothing persisted) — re-run with --commit to apply"
fi
exit "$EX_OK"
