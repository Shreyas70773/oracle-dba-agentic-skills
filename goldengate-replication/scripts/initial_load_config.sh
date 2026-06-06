#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# GoldenGate initial-load configuration generator for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem.
#
# WHAT THIS DOES (the reversible, L2 half of the L3 "Initial load configuration" task):
#   * Captures the instantiation SCN and source readiness via dba_ai_conn (read-only).
#   * GENERATES the GoldenGate artifacts for a Data-Pump-based initial load:
#       - an initial-load Replicat parameter file (target apply with HANDLECOLLISIONS
#         and AFTERCSN wiring guidance),
#       - an admin-client OBEY script that ADD/START the change-sync Extract and the
#         initial-load Replicat in the correct order,
#       - a Data Pump expdp/impdp parfile pair pinned to the instantiation SCN.
#   * Writes them under a config dir (default /etc/oracle-dba/goldengate/initial-load).
#   * Idempotent: if the artifacts already exist with the SAME instantiation SCN and
#     map spec -> no-op (exit 0). Re-running with a NEW SCN regenerates (and backs up
#     the prior set), which is reversible.
#   * Dry-run is DEFAULT: prints what WOULD be written, changes nothing.
#
# WHAT THIS DOES NOT DO (by policy):
#   * It does NOT run expdp/impdp, does NOT start GoldenGate processes, and does NOT
#     perform the cutover. Driving the actual instantiation (a structural, one-way
#     destructive operation against the target) is TIER 3 -> see
#     references/runbooks.md#initial-load. This script only PREPARES copy-pasteable,
#     reviewed artifacts. The host execution will later front a guarded
#     "oracle-dba-ops" MCP; for now it is operator-driven from the runbook.
#
# Credentials: all DB work is via the wallet-backed saved connection dba_ai_conn.
#   The generated expdp/impdp parfiles reference a wallet TNS alias (/@<alias>),
#   NEVER a username/password. No plaintext anywhere.
#
# Usage:
#   initial_load_config.sh --map "HR.*,SALES.*" --schemas HR,SALES \
#       --source-alias dba_ai_conn --target-alias tgt_dba_conn [options]
#
# Options:
#   --map SPEC            Replicat MAP source spec, CSV of owner.obj or owner.* (required)
#   --schemas CSV         schemas to instantiate (drives expdp SCHEMAS=, required)
#   --source-alias NAME   wallet TNS alias for source expdp (default dba_ai_conn)
#   --target-alias NAME   wallet TNS alias for target impdp/Replicat (required)
#   --replicat-name NAME  initial-load Replicat group name (default RINIT)
#   --extract-name NAME   change-sync Extract group name (default ECHG, started first)
#   --directory NAME      Oracle DIRECTORY object for the dump (default DATA_PUMP_DIR)
#   --config-dir PATH     where to write artifacts (default /etc/oracle-dba/goldengate/initial-load)
#   --scn N               override instantiation SCN (default: read live from source)
#   --execute             write the artifacts (otherwise preview only)
#   --dry-run             force preview (default)
#   -h | --help
#
# Exit codes: see _common conventions (0 ok/noop, 2 usage, 3 precheck, 4 connect,
#   5 dryrun-guard, 7 postcheck, 8 secret).

set -euo pipefail

SKILL="goldengate"
TASK="initial-load-config"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="$SCRIPT_DIR/../sql"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

print_banner "$TIER" "REVERSIBLE" "GoldenGate initial-load config gen ; --dry-run default ; --execute to act"

usage() { sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; }

ORIG_ARGS=("$@")

# ---- defaults ----
MAP_SPEC=""
SCHEMAS=""
SOURCE_ALIAS="$ODB_CONN_NAME"
TARGET_ALIAS=""
REPLICAT_NAME="RINIT"
EXTRACT_NAME="ECHG"
DIRECTORY="DATA_PUMP_DIR"
CONFIG_DIR="/etc/oracle-dba/goldengate/initial-load"
SCN_OVERRIDE=""

# ---- parse args ----
while [ "$#" -gt 0 ]; do
  case "$1" in
    --map)           MAP_SPEC="${2:?}"; shift 2 ;;
    --schemas)       SCHEMAS="${2:?}"; shift 2 ;;
    --source-alias)  SOURCE_ALIAS="${2:?}"; shift 2 ;;
    --target-alias)  TARGET_ALIAS="${2:?}"; shift 2 ;;
    --replicat-name) REPLICAT_NAME="${2:?}"; shift 2 ;;
    --extract-name)  EXTRACT_NAME="${2:?}"; shift 2 ;;
    --directory)     DIRECTORY="${2:?}"; shift 2 ;;
    --config-dir)    CONFIG_DIR="${2:?}"; shift 2 ;;
    --scn)           SCN_OVERRIDE="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)       usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

require_dry_run "${ORIG_ARGS[@]}"

# ---- validate args ----
if [ -z "$MAP_SPEC" ] || [ -z "$SCHEMAS" ] || [ -z "$TARGET_ALIAS" ]; then
  echo "ERROR: --map, --schemas and --target-alias are required." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing required args"
  exit "$EX_USAGE"
fi

# Refuse plaintext creds smuggled into any alias.
for a in "$SOURCE_ALIAS" "$TARGET_ALIAS"; do
  case "$a" in
    */*@*|*password=*|*PASSWORD=*)
      echo "ERROR: aliases must be wallet TNS aliases, never user/pass." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_SECRET" -- "plaintext alias rejected"
      exit "$EX_SECRET" ;;
  esac
done

# ---- resolve the instantiation SCN (read-only via dba_ai_conn) ----
INSTANTIATION_SCN="$SCN_OVERRIDE"
if [ -z "$INSTANTIATION_SCN" ]; then
  SCN_OUT="$(connect_db "$SKILL" "$TASK" \
    "VARIABLE require_ready VARCHAR2(1)
VARIABLE load_schemas VARCHAR2(4000)
EXEC :require_ready := 'N'; :load_schemas := '$SCHEMAS';
@$SQL_DIR/initial_load_readiness.sql" 2>/dev/null || true)"
  INSTANTIATION_SCN="$(printf '%s\n' "$SCN_OUT" | sed -n 's/.*KEYVAL instantiation_scn=\([0-9]\{1,\}\).*/\1/p' | head -n1)"
fi
if ! printf '%s' "$INSTANTIATION_SCN" | grep -Eq '^[0-9]+$'; then
  echo "ERROR: could not determine instantiation SCN (DB unreachable? pass --scn N)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_CONNECT" -- "no instantiation SCN"
  exit "$EX_CONNECT"
fi

REPL_PRM="$CONFIG_DIR/${REPLICAT_NAME}.prm"
EXT_PRM="$CONFIG_DIR/${EXTRACT_NAME}.prm"
OBEY="$CONFIG_DIR/initial_load_${REPLICAT_NAME}.oby"
EXP_PAR="$CONFIG_DIR/expdp_initial_${INSTANTIATION_SCN}.par"
IMP_PAR="$CONFIG_DIR/impdp_initial_${INSTANTIATION_SCN}.par"
SCN_MARKER="$CONFIG_DIR/.instantiation_scn"

# ---- idempotency: same SCN + same map already generated -> no-op ----
if [ -f "$SCN_MARKER" ] && [ -f "$REPL_PRM" ] && [ -f "$OBEY" ]; then
  PREV_SCN="$(cat "$SCN_MARKER" 2>/dev/null || true)"
  PREV_MAP="$(sed -n 's/^MAP_SPEC=//p' "$SCN_MARKER.meta" 2>/dev/null || true)"
  if [ "$PREV_SCN" = "$INSTANTIATION_SCN" ] && [ "$PREV_MAP" = "$MAP_SPEC" ]; then
    echo "[noop] Initial-load artifacts already generated for SCN $INSTANTIATION_SCN and this map." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop scn="$INSTANTIATION_SCN" replicat="$REPLICAT_NAME" -- "artifacts current; idempotent no-op"
    exit "$EX_OK"
  fi
fi

# ---- build artifact bodies into temp, then preview or write ----
TMP="$(mktemp -d -t gg_initload.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/$(basename "$REPL_PRM")" <<EOF
-- Initial-load Replicat (apply during/after Data Pump load). 19c & 23ai identical.
-- Generated $(date -u +%Y-%m-%dT%H:%M:%SZ) for instantiation SCN $INSTANTIATION_SCN.
REPLICAT $REPLICAT_NAME
SETENV (ORACLE_SID="<TARGET_SID>")
-- Target apply uses the wallet alias; no plaintext credentials.
USERIDALIAS $TARGET_ALIAS
-- During the catch-up window, tolerate rows already present from the dump:
HANDLECOLLISIONS
ASSUMETARGETDEFS
DISCARDFILE ./dirrpt/${REPLICAT_NAME}.dsc, APPEND, MEGABYTES 100
-- Apply only transactions AFTER the instantiation point (the dump's consistent SCN):
-- (the AFTERCSN is supplied at START time in the OBEY file, not hard-coded here)
MAP ${MAP_SPEC%%,*}, TARGET ${MAP_SPEC%%,*};
EOF
# Expand multi-entry MAP spec into one MAP line per source object.
{
  IFS=','; for m in $MAP_SPEC; do
    [ "$m" = "${MAP_SPEC%%,*}" ] && continue
    echo "MAP $m, TARGET $m;"
  done
} >> "$TMP/$(basename "$REPL_PRM")"

cat > "$TMP/$(basename "$EXT_PRM")" <<EOF
-- Change-sync Integrated Extract (started BEFORE the load so no changes are lost).
-- 19c & 23ai identical. Begins capturing at "now"; the dump is taken AT the
-- FLASHBACK_SCN pinned in the expdp parfile, and Replicat applies AFTERCSN that SCN.
EXTRACT $EXTRACT_NAME
USERIDALIAS $SOURCE_ALIAS
EXTTRAIL ./dirdat/ec
-- Capture the same objects being instantiated:
TABLE ${MAP_SPEC%%,*};
EOF
{
  IFS=','; for m in $MAP_SPEC; do
    [ "$m" = "${MAP_SPEC%%,*}" ] && continue
    echo "TABLE $m;"
  done
} >> "$TMP/$(basename "$EXT_PRM")"

cat > "$TMP/$(basename "$OBEY")" <<EOF
-- Admin-client OBEY script: ordered initial-load instantiation (operator-run).
-- 19c & 23ai (Microservices / Classic admin client). Run AFTER pre-flight in
-- references/runbooks.md#initial-load. Instantiation SCN = $INSTANTIATION_SCN.
--
-- 1) Register + start change-sync Extract FIRST (captures changes during the load):
DBLOGIN USERIDALIAS $SOURCE_ALIAS
REGISTER EXTRACT $EXTRACT_NAME DATABASE
ADD EXTRACT $EXTRACT_NAME, INTEGRATED TRANLOG, BEGIN NOW
ADD EXTTRAIL ./dirdat/ec, EXTRACT $EXTRACT_NAME
START EXTRACT $EXTRACT_NAME
--
-- 2) (Operator) Take the Data Pump export AT the instantiation SCN and import it
--    on the target -- see expdp/impdp parfiles in this directory.
--
-- 3) Add + start the initial-load Replicat applying ONLY changes after the SCN:
DBLOGIN USERIDALIAS $TARGET_ALIAS
ADD REPLICAT $REPLICAT_NAME, INTEGRATED, EXTTRAIL ./dirdat/ec
START REPLICAT $REPLICAT_NAME, AFTERCSN $INSTANTIATION_SCN
--
-- 4) Once lag ~0 and no collisions, REMOVE HANDLECOLLISIONS:
-- SEND REPLICAT $REPLICAT_NAME, NOHANDLECOLLISIONS
EOF

cat > "$TMP/$(basename "$EXP_PAR")" <<EOF
DIRECTORY=$DIRECTORY
DUMPFILE=gg_initial_${INSTANTIATION_SCN}_%U.dmp
LOGFILE=gg_initial_${INSTANTIATION_SCN}.explog
SCHEMAS=$SCHEMAS
FLASHBACK_SCN=$INSTANTIATION_SCN
PARALLEL=4
REUSE_DUMPFILES=NO
LOGTIME=ALL
EOF

cat > "$TMP/$(basename "$IMP_PAR")" <<EOF
DIRECTORY=$DIRECTORY
DUMPFILE=gg_initial_${INSTANTIATION_SCN}_%U.dmp
LOGFILE=gg_initial_${INSTANTIATION_SCN}.implog
SCHEMAS=$SCHEMAS
PARALLEL=4
TABLE_EXISTS_ACTION=TRUNCATE
LOGTIME=ALL
EOF

# ---- DRY-RUN preview ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would write to $CONFIG_DIR -----" >&2
  for f in "$TMP"/*; do
    echo "===== $(basename "$f") =====" >&2
    cat "$f" >&2
  done
  echo "----- [dry-run] operator runs expdp/@$SOURCE_ALIAS + impdp/@$TARGET_ALIAS per runbook -----" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop scn="$INSTANTIATION_SCN" replicat="$REPLICAT_NAME" extract="$EXTRACT_NAME" -- "dry-run preview; --execute to write artifacts"
  exit "$EX_OK"
fi

# ---- EXECUTE: write artifacts (reversible: back up any prior set first) ----
mkdir -p "$CONFIG_DIR/dirrpt" "$CONFIG_DIR/dirdat" 2>/dev/null || true
if [ -f "$REPL_PRM" ]; then
  BACKUP="$CONFIG_DIR/.bak_$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$BACKUP"
  cp -p "$CONFIG_DIR"/*.prm "$CONFIG_DIR"/*.oby "$CONFIG_DIR"/*.par "$BACKUP"/ 2>/dev/null || true
  echo "[execute] prior artifacts backed up to $BACKUP" >&2
fi
cp -p "$TMP"/* "$CONFIG_DIR"/
printf '%s\n' "$INSTANTIATION_SCN" > "$SCN_MARKER"
printf 'MAP_SPEC=%s\n' "$MAP_SPEC" > "$SCN_MARKER.meta"

# ---- postcheck: required artifacts present and SCN marker matches ----
il_postcheck() {
  [ -f "$REPL_PRM" ] && [ -f "$EXT_PRM" ] && [ -f "$OBEY" ] \
    && [ "$(cat "$SCN_MARKER")" = "$INSTANTIATION_SCN" ]
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "initial-load artifacts written for SCN $INSTANTIATION_SCN" -- il_postcheck; then
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false instantiation_scn "$INSTANTIATION_SCN"
log_event "$SKILL" "$TASK" "$TIER" false ok scn="$INSTANTIATION_SCN" config_dir="$CONFIG_DIR" replicat="$REPLICAT_NAME" -- "initial-load artifacts generated; execute the load per runbook (T3)"
exit "$EX_OK"
