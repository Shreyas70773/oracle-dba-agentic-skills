#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Create / configure an Oracle Net listener (listener.ora) and start it via lsnrctl.
# Oracle 19c & 23ai, EE, single_instance / Data Guard, on-prem.
#
# HOST/OS operation (writes $ORACLE_HOME or $TNS_ADMIN/listener.ora, runs lsnrctl).
# Mechanism: script. CANNOT go through SQLcl MCP (host commands are blocked at
# restrict level 4). Intended to later front a guarded "oracle-dba-ops" MCP tool.
# Uses OS/grid authentication only; NO plaintext credentials anywhere.
#
# Idempotent:
#   * If listener.ora already contains the named listener on the requested
#     host/port AND the listener is running -> no-op.
#   * Otherwise it writes/refreshes the listener entry (backing up the existing
#     listener.ora first) and (re)loads/starts the listener.
# Reversible: the previous listener.ora is backed up; stop/remove guidance is in
# runbooks.md only for full removal (low risk, but documented).
#
# Usage:
#   listener_configure.sh --name LISTENER --port 1521 --host db01.example.com     # dry-run (default)
#   listener_configure.sh --name LISTENER --port 1521 --host db01.example.com --execute
#   listener_configure.sh --name LISTENER --status                                 # T1 read-only status
#   Optional: --tns-admin /path  (defaults to $TNS_ADMIN or $ORACLE_HOME/network/admin)
#             --protocol TCP|TCPS (default TCP)
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

LSNR_NAME="LISTENER"
PORT="1521"
HOSTNM=""
PROTOCOL="TCP"
TNS_ADMIN_DIR="${TNS_ADMIN:-}"
STATUS_ONLY="no"
ORIG_ARGS=("$@")

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)      LSNR_NAME="${2:?}"; shift 2 ;;
    --port)      PORT="${2:?}"; shift 2 ;;
    --host)      HOSTNM="${2:?}"; shift 2 ;;
    --protocol)  PROTOCOL="${2:?}"; shift 2 ;;
    --tns-admin) TNS_ADMIN_DIR="${2:?}"; shift 2 ;;
    --status)    STATUS_ONLY="yes"; shift ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

# Resolve TNS_ADMIN if not given.
if [ -z "$TNS_ADMIN_DIR" ]; then
  if [ -n "${ORACLE_HOME:-}" ]; then
    TNS_ADMIN_DIR="$ORACLE_HOME/network/admin"
  else
    echo "ERROR: cannot resolve TNS_ADMIN; set \$TNS_ADMIN or \$ORACLE_HOME, or pass --tns-admin." >&2
    log_event "$SKILL" "listener-config" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "no TNS_ADMIN"
    exit "$EX_USAGE"
  fi
fi
LSNR_ORA="$TNS_ADMIN_DIR/listener.ora"

# --------------------------- STATUS (T1) -----------------------------------
if [ "$STATUS_ONLY" = "yes" ]; then
  print_banner "T1" "OBSERVE" "lsnrctl status (read-only)"
  if ! command -v lsnrctl >/dev/null 2>&1; then
    echo "ERROR: lsnrctl not found on PATH (ORACLE_HOME/bin not in PATH?)." >&2
    log_event "$SKILL" "listener-status" T1 false fail code="$EX_CONNECT" -- "lsnrctl not found"
    exit "$EX_CONNECT"
  fi
  TNS_ADMIN="$TNS_ADMIN_DIR" lsnrctl status "$LSNR_NAME" || true
  log_event "$SKILL" "listener-status" T1 false ok name="$LSNR_NAME" -- "listener status reported"
  exit "$EX_OK"
fi

# --------------------------- validation ------------------------------------
valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_]{0,62}$'; }
valid_port()  { printf '%s' "$1" | grep -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
valid_host()  { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._-]{1,253}$'; }

TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

[ -z "$HOSTNM" ] && HOSTNM="$(hostname -f 2>/dev/null || hostname)"

if ! valid_ident "$LSNR_NAME"; then
  echo "ERROR: --name '$LSNR_NAME' is not a valid listener name." >&2
  log_event "$SKILL" "listener-config" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid listener name"; exit "$EX_USAGE"
fi
if ! valid_port "$PORT"; then
  echo "ERROR: --port '$PORT' is invalid (1-65535)." >&2
  log_event "$SKILL" "listener-config" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid port"; exit "$EX_USAGE"
fi
if ! valid_host "$HOSTNM"; then
  echo "ERROR: --host '$HOSTNM' is invalid." >&2
  log_event "$SKILL" "listener-config" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "invalid host"; exit "$EX_USAGE"
fi
case "$PROTOCOL" in TCP|TCPS) : ;; *) echo "ERROR: --protocol must be TCP or TCPS." >&2; exit "$EX_USAGE" ;; esac

TASK="listener-config"
print_banner "$TIER" "REVERSIBLE" "configure listener $LSNR_NAME on $HOSTNM:$PORT ; --dry-run default ; --execute to act"

# Desired stanza for this listener.
read -r -d '' DESIRED <<EOF || true
$LSNR_NAME =
  (DESCRIPTION_LIST =
    (DESCRIPTION =
      (ADDRESS = (PROTOCOL = $PROTOCOL)(HOST = $HOSTNM)(PORT = $PORT))
      (ADDRESS = (PROTOCOL = IPC)(KEY = EXTPROC1521))
    )
  )
EOF

# Idempotency check: does listener.ora already define this exact endpoint and is
# the listener already running on it?
already_configured() {
  [ -f "$LSNR_ORA" ] || return 1
  grep -q "^$LSNR_NAME *=" "$LSNR_ORA" 2>/dev/null || return 1
  grep -Eq "HOST *= *$HOSTNM\b" "$LSNR_ORA" 2>/dev/null || return 1
  grep -Eq "PORT *= *$PORT\b" "$LSNR_ORA" 2>/dev/null || return 1
  return 0
}
listener_running() {
  command -v lsnrctl >/dev/null 2>&1 || return 1
  TNS_ADMIN="$TNS_ADMIN_DIR" lsnrctl status "$LSNR_NAME" >/dev/null 2>&1
}

# --------------------------- DRY-RUN (default) -----------------------------
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] listener.ora target: $LSNR_ORA -----" >&2
  echo "----- [dry-run] would ensure this stanza exists: -----" >&2
  printf '%s\n' "$DESIRED" >&2
  if already_configured && listener_running; then
    echo "(idempotent: listener '$LSNR_NAME' already configured on $HOSTNM:$PORT and running -> no-op)" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$LSNR_NAME" host="$HOSTNM" port="$PORT" -- "dry-run: already configured+running"
  else
    echo "----- [dry-run] would: backup listener.ora -> write stanza -> 'lsnrctl reload/start $LSNR_NAME' -----" >&2
    log_event "$SKILL" "$TASK" "$TIER" true noop name="$LSNR_NAME" host="$HOSTNM" port="$PORT" -- "dry-run preview; --execute to configure+start"
  fi
  exit "$EX_OK"
fi

# --------------------------- EXECUTE ---------------------------------------
if ! command -v lsnrctl >/dev/null 2>&1; then
  echo "ERROR: lsnrctl not found on PATH." >&2
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_CONNECT" -- "lsnrctl not found"; exit "$EX_CONNECT"
fi

# Precheck: TNS_ADMIN dir writable.
tns_writable() { mkdir -p "$TNS_ADMIN_DIR" 2>/dev/null && [ -w "$TNS_ADMIN_DIR" ]; }
if ! precheck "$SKILL" "$TASK" "$TIER" "TNS_ADMIN dir writable" -- tns_writable; then
  exit "$EX_PRECHECK"
fi

if already_configured && listener_running; then
  log_event "$SKILL" "$TASK" "$TIER" false noop name="$LSNR_NAME" host="$HOSTNM" port="$PORT" -- "listener already configured+running (idempotent no-op)"
  exit "$EX_OK"
fi

# Back up existing listener.ora (timestamped) before any change.
if [ -f "$LSNR_ORA" ]; then
  BAK="$LSNR_ORA.bak.$(date -u +%Y%m%dT%H%M%SZ)"
  cp -p "$LSNR_ORA" "$BAK"
  echo "[info] backed up existing listener.ora -> $BAK" >&2
  # Remove any prior stanza for THIS listener name (replace, not duplicate).
  # Keep everything except a leading "<NAME> =" block up to the next top-level entry.
  awk -v n="$LSNR_NAME" '
    $0 ~ "^"n" *=" {skip=1}
    skip && /^[A-Za-z0-9_]+ *=/ && $0 !~ "^"n" *=" {skip=0}
    !skip {print}
  ' "$BAK" > "$LSNR_ORA.tmp" && mv "$LSNR_ORA.tmp" "$LSNR_ORA"
fi

# Append the desired stanza.
{
  printf '\n# --- listener %s managed by oracle-dba provisioning (%s) ---\n' "$LSNR_NAME" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s\n' "$DESIRED"
} >> "$LSNR_ORA"

# (Re)load: start if not running, reload if running.
if listener_running; then
  TNS_ADMIN="$TNS_ADMIN_DIR" lsnrctl reload "$LSNR_NAME" || {
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$LSNR_NAME" -- "lsnrctl reload failed"; exit "$EX_GENERAL"; }
else
  TNS_ADMIN="$TNS_ADMIN_DIR" lsnrctl start "$LSNR_NAME" || {
    log_event "$SKILL" "$TASK" "$TIER" false fail code="$EX_GENERAL" name="$LSNR_NAME" -- "lsnrctl start failed"; exit "$EX_GENERAL"; }
fi

# Postcheck: listener is up and listening on the requested endpoint.
listener_postcheck() {
  TNS_ADMIN="$TNS_ADMIN_DIR" lsnrctl status "$LSNR_NAME" 2>/dev/null | grep -Eq "PORT=$PORT|PORT = $PORT"
}
if ! postcheck "$SKILL" "$TASK" "$TIER" "listener up on port $PORT" -- listener_postcheck; then
  exit "$EX_POSTCHECK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok name="$LSNR_NAME" host="$HOSTNM" port="$PORT" -- "listener configured and running"
exit "$EX_OK"
