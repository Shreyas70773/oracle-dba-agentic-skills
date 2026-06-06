#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | materialized-view replication refresh ; --dry-run default ; --execute to act
#
# On-demand refresh of replication materialized views (MVs over DB links / snapshots)
# and refresh groups, for Oracle DB 19c & 23ai, EE, single_instance / Data Guard.
#
# Why T2 (reversible): a refresh recomputes the MV from its master(s). It does NOT drop
# the MV, the MV log, or master data; re-running it just re-syncs. It can be a heavy
# workload, so it is gated by the dry-run default + explicit --execute, with a precheck
# (targets exist) and a postcheck (targets now FRESH).
#
# Idempotency: a read-only staleness check (sql/mview_status.sql) runs first. If every
# target is already FRESH, the refresh is a clean no-op (exit 0) — we do not spend work
# re-refreshing fresh MVs unless --force is given.
#
# In-DB only: all work goes through SQLcl saved connection dba_ai_conn (wallet). The
# host wrapper just enforces tiering, idempotency, dry-run and logging. No SYSDBA,
# no plaintext credentials.
#
# Usage:
#   mview_refresh.sh --mviews HR.MV_SALES,HR.MV_CUST [--method F|C|?|A] [--non-atomic] [--execute]
#   mview_refresh.sh --group  HR.RG_SALES [--execute]
#   mview_refresh.sh --mviews HR.MV_SALES --force [--execute]     # refresh even if FRESH
#
# Options:
#   --mviews CSV    comma-separated OWNER.MVIEW list  (mutually exclusive with --group)
#   --group  NAME   refresh-group name OWNER.GROUP    (atomic group refresh)
#   --method CHAR   F=fast C=complete ?=force A=always  (default ?)
#   --non-atomic    atomic_refresh=FALSE (faster, less consistent; default atomic TRUE)
#   --force         refresh even if targets already report FRESH (skip the no-op short-circuit)
#   --execute       actually refresh (otherwise dry-run preview only)
#   --dry-run       force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck).

set -euo pipefail

SKILL="goldengate"
TASK="mview-refresh"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

MVIEWS=""
GROUP=""
METHOD="?"
ATOMIC="TRUE"
FORCE="no"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --mviews)     MVIEWS="${2:?}"; shift 2 ;;
    --group)      GROUP="${2:?}"; shift 2 ;;
    --method)     METHOD="${2:?}"; shift 2 ;;
    --non-atomic) ATOMIC="FALSE"; shift ;;
    --force)      FORCE="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "materialized view refresh ; --dry-run default ; --execute to act"

# ---- validate target selection ----
if [ -z "$MVIEWS" ] && [ -z "$GROUP" ]; then
  echo "ERROR: specify --mviews CSV or --group NAME." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "no target selected"
  exit "$EX_USAGE"
fi
if [ -n "$MVIEWS" ] && [ -n "$GROUP" ]; then
  echo "ERROR: --mviews and --group are mutually exclusive." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "conflicting target selection"
  exit "$EX_USAGE"
fi
case "$METHOD" in
  F|C|\?|A) : ;;
  *) echo "ERROR: --method must be one of F|C|?|A." >&2
     log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "bad method '$METHOD'"
     exit "$EX_USAGE" ;;
esac

# Names: allow OWNER.OBJECT[,OWNER.OBJECT...] identifiers only — no quotes/spaces/semicolons
# so nothing can be injected into the DEFINE / PL-SQL payload.
TARGET_LIST="${MVIEWS:-$GROUP}"
if ! printf '%s' "$TARGET_LIST" | grep -Eq '^[A-Za-z][A-Za-z0-9_$#]*(\.[A-Za-z][A-Za-z0-9_$#]*)?(,[A-Za-z][A-Za-z0-9_$#]*(\.[A-Za-z][A-Za-z0-9_$#]*)?)*$'; then
  echo "ERROR: target list '$TARGET_LIST' contains invalid identifier characters." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid target identifiers"
  exit "$EX_USAGE"
fi
if ! _odb_assert_no_plaintext_secret "$TARGET_LIST"; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext secret in args"
  exit "$EX_SECRET"
fi

if [ -n "$GROUP" ]; then KIND="GROUP"; else KIND="MVIEW"; fi

if ! command -v "$ODB_SQLCL_BIN" >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "sqlcl not found"
  exit "$EX_CONNECT"
fi

# ---- idempotency: read current staleness (read-only). Skip if all FRESH (unless --force). ----
# Only meaningful for the MVIEW kind; for GROUP we always run unless --force says skip-check.
all_fresh="no"
if [ "$KIND" = "MVIEW" ] && [ "$FORCE" != "yes" ]; then
  STALE_OUT="$(connect_db "$SKILL" "$TASK" \
    "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT COUNT(*) FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL) IS NOT NULL)
   AND staleness NOT IN ('FRESH');" 2>/dev/null || true)"
  # If the count of NON-FRESH targets is 0 -> all fresh -> no-op.
  if printf '%s\n' "$STALE_OUT" | grep -Eq '(^| )0( |$)'; then
    all_fresh="yes"
  fi
fi

if [ "$all_fresh" = "yes" ]; then
  echo "[noop] all target MVs already FRESH; nothing to refresh (use --force to override)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop target="$TARGET_LIST" -- "all targets FRESH; idempotent no-op"
  exit "$EX_OK"
fi

# ---- DRY-RUN preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would refresh ($KIND) -----" >&2
  echo "  targets : $TARGET_LIST" >&2
  if [ "$KIND" = "MVIEW" ]; then
    echo "  method  : $METHOD   atomic: $ATOMIC" >&2
    echo "  via     : DBMS_MVIEW.REFRESH(list=>'$MVIEWS', method=>'$METHOD', atomic_refresh=>$ATOMIC)" >&2
  else
    echo "  via     : DBMS_REFRESH.REFRESH('$GROUP')  [19c legacy]" >&2
    echo "            on 23ai (DBMS_REFRESH desupported) -> falls back to DBMS_MVIEW.REFRESH over the group's member MVs" >&2
  fi
  echo "  (run sql/mview_status.sql first to confirm staleness)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop target="$TARGET_LIST" kind="$KIND" method="$METHOD" atomic="$ATOMIC" -- "dry-run preview; --execute to refresh"
  exit "$EX_OK"
fi

# ---- EXECUTE ----
# Precheck: every named target exists as an MV (or the group exists). Routed through connect_db.
mv_precheck() {
  if [ "$KIND" = "MVIEW" ]; then
    connect_db "$SKILL" "$TASK" \
      "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT CASE WHEN COUNT(*) =
            (SELECT COUNT(*) FROM dual
             CONNECT BY REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL) IS NOT NULL)
       THEN 'PRECHECK_OK' ELSE 'PRECHECK_MISSING' END
  FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL) IS NOT NULL);" \
      | grep -q 'PRECHECK_OK'
  else
    # Refresh groups are 19c-legacy: DBA_RGROUP may be ABSENT on 23ai. Probe first so the
    # precheck doesn't ORA-00942. If DBA_RGROUP exists, match the group there; otherwise
    # accept the group iff its member MVs are resolvable via DBA_RCHILD (the 23ai fallback
    # path used by mview_refresh.sql). Match the OWNER.GROUP or bare GROUP form.
    connect_db "$SKILL" "$TASK" \
      "SET HEADING OFF FEEDBACK OFF SERVEROUTPUT ON PAGESIZE 0
DECLARE
  v_has_rgroup PLS_INTEGER;
  v_n          PLS_INTEGER := 0;
  v_owner      VARCHAR2(128) := UPPER(REGEXP_SUBSTR('$GROUP','[^.]+',1,1));
  v_name       VARCHAR2(128) := UPPER(REGEXP_SUBSTR('$GROUP','[^.]+',1,2));
BEGIN
  IF v_name IS NULL THEN v_name := v_owner; v_owner := NULL; END IF;
  SELECT COUNT(*) INTO v_has_rgroup
    FROM all_views WHERE owner='SYS' AND view_name='DBA_RGROUP';
  IF v_has_rgroup > 0 THEN
    EXECUTE IMMEDIATE
      'SELECT COUNT(*) FROM dba_rgroup WHERE owner||''.''||name = :g OR name = :n'
      INTO v_n USING UPPER('$GROUP'), v_name;
  ELSE
    -- 23ai: resolve members instead (fallback refresh path).
    BEGIN
      EXECUTE IMMEDIATE
        'SELECT COUNT(*) FROM dba_rchild WHERE name = :n AND (:o IS NULL OR owner = :o)'
        INTO v_n USING v_name, v_owner, v_owner;
    EXCEPTION WHEN OTHERS THEN v_n := 0; END;
  END IF;
  IF v_n > 0 THEN DBMS_OUTPUT.PUT_LINE('PRECHECK_OK');
  ELSE DBMS_OUTPUT.PUT_LINE('PRECHECK_MISSING'); END IF;
END;
/" \
      | grep -q 'PRECHECK_OK'
  fi
}
if ! precheck "$SKILL" "$TASK" "$TIER" "refresh targets exist" -- mv_precheck; then
  exit "$EX_PRECHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok target="$TARGET_LIST" kind="$KIND" method="$METHOD" atomic="$ATOMIC" -- "starting MV refresh"

if ! connect_db "$SKILL" "$TASK" \
  "DEFINE MV_LIST=$TARGET_LIST
DEFINE MV_KIND=$KIND
DEFINE MV_METHOD=$METHOD
DEFINE MV_ATOMIC=$ATOMIC
@$SQL_DIR/mview_refresh.sql"; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" target="$TARGET_LIST" -- "MV refresh failed"
  exit "$EX_GENERAL"
fi

# ---- Postcheck: MV targets now FRESH (group targets resolve through their members) ----
if [ "$KIND" = "MVIEW" ]; then
  mv_postcheck() {
    connect_db "$SKILL" "$TASK" \
      "SET HEADING OFF FEEDBACK OFF PAGESIZE 0
SELECT COUNT(*) FROM dba_mviews
 WHERE owner||'.'||mview_name IN (
   SELECT UPPER(REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL)) FROM dual
   CONNECT BY REGEXP_SUBSTR('$MVIEWS','[^,]+',1,LEVEL) IS NOT NULL)
   AND staleness NOT IN ('FRESH');" \
      | grep -Eq '(^| )0( |$)'
  }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "all target MVs FRESH after refresh" -- mv_postcheck; then
    exit "$EX_POSTCHECK"
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false mview_refresh_rc 0
log_event "$SKILL" "$TASK" "$TIER" false ok target="$TARGET_LIST" kind="$KIND" -- "MV refresh completed"
exit "$EX_OK"
