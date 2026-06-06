#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | create/configure a listener in listener.ora ; --dry-run default ; --execute to act
#
# Listener creation & configuration for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Host operation (edits $TNS_ADMIN/listener.ora and reloads) -> mechanism "script".
#
# Why T2 (reversible): writing a NAMED listener block plus (optionally) a STATIC
# SID_LIST is additive and reversible — every edit takes a timestamped backup of
# listener.ora first, and a reload (not a restart) re-reads config without dropping
# existing endpoints. Rollback = restore the printed backup and reload.
#
# What it does (idempotent):
#   * ensures TNS_ADMIN/listener.ora exists (create-if-missing)
#   * if a listener block named --listener already matches the requested host/port,
#     it NO-OPs (outcome=noop)
#   * otherwise appends/updates the block atomically (write temp, validate, swap)
#   * optionally adds a STATIC SID_LIST_<listener> entry (--static-sid / --static-service)
#     for the "static registration" half of that task (e.g. for tools that connect
#     before the instance is open, or for non-default service exposure)
#   * `lsnrctl reload` (least-disruptive) to apply, then verifies with `lsnrctl status`
#
# Static vs dynamic: this script owns the STATIC side (listener.ora SID_LIST). The
# DYNAMIC side (PMON/LREG registering service_names) is an in-DB action — see
# sql/force_service_registration.sql and sql/service_registration_status.sql.
#
# Secrets: none (listener.ora + lsnrctl use OS auth). NEVER place credentials here.
#
# Usage:
#   listener_create_config.sh --listener LISTENER --host myhost --port 1521 [--execute]
#   listener_create_config.sh --listener LIST2 --host myhost --port 1531 \
#        --static-sid ORCL --static-service orcl.example.com \
#        --oracle-home /u01/app/oracle/product/19.0.0/dbhome_1 [--execute]
#
# Env:
#   TNS_ADMIN (defaults to $ORACLE_HOME/network/admin). ODB_LISTENER as default name.
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="networking"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; }

LSNR="${ODB_LISTENER:-LISTENER}"
HOST=""
PORT="1521"
STATIC_SID=""
STATIC_SERVICE=""
ORACLE_HOME_ARG="${ORACLE_HOME:-}"
PROTO="TCP"

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --listener)        LSNR="${2:?}"; shift 2 ;;
    --host)            HOST="${2:?}"; shift 2 ;;
    --port)            PORT="${2:?}"; shift 2 ;;
    --static-sid)      STATIC_SID="${2:?}"; shift 2 ;;
    --static-service)  STATIC_SERVICE="${2:?}"; shift 2 ;;
    --oracle-home)     ORACLE_HOME_ARG="${2:?}"; shift 2 ;;
    --proto)           PROTO="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)         usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

TIER="T2"
TASK="lsnr-config"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "create/configure listener.ora ; backup+reload ; --dry-run default ; --execute to act"

# ---- validate inputs (block injection into the .ora) ----
fail_usage() { echo "ERROR: $1" >&2; log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "$1"; exit "$EX_USAGE"; }
printf '%s' "$LSNR"  | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,62}$'        || fail_usage "invalid --listener name"
[ -n "$HOST" ]                                                       || fail_usage "--host is required"
printf '%s' "$HOST"  | grep -Eq '^[A-Za-z0-9_.-]{1,253}$'            || fail_usage "invalid --host"
printf '%s' "$PORT"  | grep -Eq '^[0-9]{1,5}$'                        || fail_usage "invalid --port"
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]                           || fail_usage "--port out of range"
printf '%s' "$PROTO" | grep -Eq '^(TCP|TCPS|IPC)$'                    || fail_usage "invalid --proto (TCP|TCPS|IPC)"
if [ -n "$STATIC_SID" ]; then printf '%s' "$STATIC_SID" | grep -Eq '^[A-Za-z0-9_$#]{1,30}$' || fail_usage "invalid --static-sid"; fi
if [ -n "$STATIC_SERVICE" ]; then printf '%s' "$STATIC_SERVICE" | grep -Eq '^[A-Za-z0-9_.$#-]{1,128}$' || fail_usage "invalid --static-service"; fi

# ---- locate TNS_ADMIN / listener.ora ----
if [ -z "${TNS_ADMIN:-}" ]; then
  [ -n "$ORACLE_HOME_ARG" ] || fail_usage "set TNS_ADMIN or pass --oracle-home (or export ORACLE_HOME)"
  TNS_ADMIN="$ORACLE_HOME_ARG/network/admin"
fi
LISTENER_ORA="$TNS_ADMIN/listener.ora"

# ---- desired block text ----
desired_listener_block() {
  cat <<EOF
$LSNR =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = $PROTO)(HOST = $HOST)(PORT = $PORT))
    )
  )
EOF
}
desired_static_block() {
  [ -n "$STATIC_SID" ] || return 0
  cat <<EOF
SID_LIST_$LSNR =
  (SID_LIST =
    (SID_DESC =
      (GLOBAL_DBNAME = ${STATIC_SERVICE:-$STATIC_SID})
      (ORACLE_HOME = ${ORACLE_HOME_ARG:-\$ORACLE_HOME})
      (SID_NAME = $STATIC_SID)
    )
  )
EOF
}

# ---- idempotency probe: does listener.ora already contain a matching block? ----
already_configured() {
  [ -f "$LISTENER_ORA" ] || return 1
  # Match the listener block AND the host/port we want.
  grep -Eq "^[[:space:]]*$LSNR[[:space:]]*=" "$LISTENER_ORA" || return 1
  grep -Eiq "HOST[[:space:]]*=[[:space:]]*$HOST" "$LISTENER_ORA" || return 1
  grep -Eiq "PORT[[:space:]]*=[[:space:]]*$PORT" "$LISTENER_ORA" || return 1
  if [ -n "$STATIC_SID" ]; then
    grep -Eq "^[[:space:]]*SID_LIST_$LSNR[[:space:]]*=" "$LISTENER_ORA" || return 1
    grep -Eiq "SID_NAME[[:space:]]*=[[:space:]]*$STATIC_SID" "$LISTENER_ORA" || return 1
  fi
  return 0
}

# ---- DRY RUN ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] target file: $LISTENER_ORA -----" >&2
  echo "----- [dry-run] would ensure this listener block exists: -----" >&2
  desired_listener_block >&2
  if [ -n "$STATIC_SID" ]; then echo "----- [dry-run] plus this STATIC SID_LIST block: -----" >&2; desired_static_block >&2; fi
  echo "----- [dry-run] then: backup listener.ora -> lsnrctl reload $LSNR -> lsnrctl status $LSNR -----" >&2
  if already_configured; then
    echo "(idempotent: listener.ora ALREADY matches -> this would be a NO-OP)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop listener="$LSNR" file="$LISTENER_ORA" -- "dry-run: already configured; --execute would no-op"
  else
    log_event "$SKILL" "$TASK" "$TIER" true noop listener="$LSNR" file="$LISTENER_ORA" -- "dry-run preview; --execute to write+reload"
  fi
  exit "$EX_OK"
fi

# ---- EXECUTE ----
# Idempotent no-op if already configured.
if already_configured; then
  echo "listener.ora already matches the requested config for '$LSNR' (noop)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false noop listener="$LSNR" file="$LISTENER_ORA" -- "already configured; nothing to change"
  exit "$EX_OK"
fi

mkdir -p "$TNS_ADMIN"
touch "$LISTENER_ORA"

# Precheck: TNS_ADMIN writable.
precheck "$SKILL" "$TASK" "$TIER" "TNS_ADMIN writable" -- bash -c "[ -w '$TNS_ADMIN' ] && [ -w '$LISTENER_ORA' ]" || exit "$EX_PRECHECK"

# Backup (timestamped) so the change is reversible.
BACKUP="$LISTENER_ORA.$(date -u +%Y%m%dT%H%M%SZ).bak"
cp -p "$LISTENER_ORA" "$BACKUP"
echo "Backed up $LISTENER_ORA -> $BACKUP (rollback: restore this file and 'lsnrctl reload $LSNR')." >&2
log_event "$SKILL" "$TASK" "$TIER" false ok backup="$BACKUP" -- "listener.ora backed up before edit"

# Build the new file atomically: drop any old block(s) for this listener, append fresh.
TMP="$(mktemp "${LISTENER_ORA}.XXXXXX")"
# Remove an existing "<LSNR> =" block and "SID_LIST_<LSNR> =" block (awk paragraph-aware
# by leading-token), then append the desired ones.
awk -v l="$LSNR" '
  BEGIN { skip=0 }
  # start of a top-level assignment block at column 0
  /^[A-Za-z]/ {
    if ($0 ~ "^"l"[ \t]*=" || $0 ~ "^SID_LIST_"l"[ \t]*=") { skip=1 } else { skip=0 }
  }
  { if (!skip) print }
' "$LISTENER_ORA" > "$TMP"

{
  echo ""
  desired_listener_block
  if [ -n "$STATIC_SID" ]; then echo ""; desired_static_block; fi
} >> "$TMP"

# Swap into place.
mv "$TMP" "$LISTENER_ORA"
log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LSNR" host="$HOST" port="$PORT" static="${STATIC_SID:-none}" -- "listener.ora updated"

# Apply with the least-disruptive reload (falls back to start if down).
if command -v lsnrctl >/dev/null 2>&1; then
  if lsnrctl status "$LSNR" >/dev/null 2>&1; then
    lsnrctl reload "$LSNR" || true
  else
    lsnrctl start "$LSNR" || true
  fi
else
  echo "WARN: lsnrctl not on PATH; edited listener.ora but could not reload. Reload manually." >&2
fi

# Postcheck: listener answers and (if static) advertises the SID/service.
post_ok() {
  lsnrctl status "$LSNR" >/dev/null 2>&1 || return 1
  if [ -n "$STATIC_SID" ]; then
    lsnrctl status "$LSNR" 2>/dev/null | grep -Eiq "(Instance \"$STATIC_SID\"|Service \"${STATIC_SERVICE:-$STATIC_SID}\")" || return 1
  fi
  return 0
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "listener $LSNR up and advertising config" -- post_ok; then
  echo "Postcheck failed. To roll back: cp '$BACKUP' '$LISTENER_ORA' && lsnrctl reload $LSNR" >&2
  exit "$EX_POSTCHECK"
fi

emit_metric "$SKILL" "$TASK" "$TIER" false listener_configured 1
log_event "$SKILL" "$TASK" "$TIER" false ok listener="$LSNR" -- "listener created/configured and verified; backup at $BACKUP"
exit "$EX_OK"
