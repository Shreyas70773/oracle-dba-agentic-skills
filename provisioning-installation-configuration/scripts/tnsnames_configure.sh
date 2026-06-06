#!/usr/bin/env bash
# TIER: T1/T2 | OBSERVE+REVERSIBLE | check=T1 read-only ; add-alias/set-sqlnet=T2 (--dry-run default ; --execute)
#
# tnsnames.ora / sqlnet.ora setup for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# HOST/OS operation (edits $TNS_ADMIN/tnsnames.ora and sqlnet.ora, runs tnsping).
# mechanism: script. CANNOT go through SQLcl MCP (host file edits blocked at restrict
# level 4). No credentials are written to these files (TNS aliases are connection
# descriptors only; passwords live in the Oracle Wallet keyed to the alias).
#
# Subcommands:
#   check  [--alias NAME]                       (T1) tnsping all or one alias. Read-only.
#   add-alias --alias NAME --host H --port P --service S [--protocol TCP|TCPS]
#                                               (T2) ensure a tnsnames alias exists (idempotent).
#   set-sqlnet --key K --value V                (T2) set ONE sqlnet.ora parameter (idempotent).
#
# Idempotent: add-alias no-ops if an identical descriptor for NAME exists; set-sqlnet
#   no-ops if the key already equals the value. Reversible: tnsnames.ora / sqlnet.ora
#   are backed up (timestamped) before any change; revert by restoring the backup or
#   re-running with prior values. Editing connection descriptors does not touch data.
#
# Secrets: NEVER a password in tnsnames/sqlnet. Wallet only. No SYSDBA.
#
# Usage:
#   tnsnames_configure.sh check
#   tnsnames_configure.sh add-alias --alias SALESDB --host db01 --port 1521 --service sales.example.com --execute
#   tnsnames_configure.sh set-sqlnet --key SQLNET.WALLET_OVERRIDE --value TRUE --execute
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="provisioning"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

resolve_tns_admin() {
  if [ -n "${TNS_ADMIN:-}" ]; then echo "$TNS_ADMIN"; return 0; fi
  if [ -n "${ORACLE_HOME:-}" ]; then echo "$ORACLE_HOME/network/admin"; return 0; fi
  return 1
}

SUBCMD="${1:-}"
[ -n "$SUBCMD" ] && shift || true
case "$SUBCMD" in
  check|add-alias|set-sqlnet) : ;;
  -h|--help|"") usage; [ -z "$SUBCMD" ] && exit "$EX_USAGE" || exit "$EX_OK" ;;
  *) echo "ERROR: unknown subcommand '$SUBCMD' (expected check|add-alias|set-sqlnet)." >&2; usage; exit "$EX_USAGE" ;;
esac

ORIG_ARGS=("$@")
ALIAS="" ; HOSTNM="" ; PORT="1521" ; SERVICE="" ; PROTOCOL="TCP" ; SQLNET_KEY="" ; SQLNET_VAL="" ; TNS_ADMIN_DIR=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --alias)     ALIAS="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --host)      HOSTNM="${2:?}"; shift 2 ;;
    --port)      PORT="${2:?}"; shift 2 ;;
    --service)   SERVICE="${2:?}"; shift 2 ;;
    --protocol)  PROTOCOL="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --key)       SQLNET_KEY="$(printf '%s' "${2:?}" | tr 'a-z' 'A-Z')"; shift 2 ;;
    --value)     SQLNET_VAL="${2:?}"; shift 2 ;;
    --tns-admin) TNS_ADMIN_DIR="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)   usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

[ -z "$TNS_ADMIN_DIR" ] && TNS_ADMIN_DIR="$(resolve_tns_admin || true)"
if [ -z "$TNS_ADMIN_DIR" ]; then
  echo "ERROR: cannot resolve TNS_ADMIN; set \$TNS_ADMIN or \$ORACLE_HOME, or pass --tns-admin." >&2
  log_event "$SKILL" "tns-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "no TNS_ADMIN"
  exit "$EX_USAGE"
fi
TNSNAMES="$TNS_ADMIN_DIR/tnsnames.ora"
SQLNET="$TNS_ADMIN_DIR/sqlnet.ora"

# Reject credential-looking inputs (never store secrets in net config).
for f in "$HOSTNM" "$SERVICE" "$SQLNET_VAL"; do
  case "$f" in
    */*@*|*password=*|*PASSWORD=*) echo "ERROR: credential-looking value rejected; net config holds no secrets (wallet only)." >&2
      log_event "$SKILL" "tns-$SUBCMD" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext value rejected"; exit "$EX_SECRET" ;;
  esac
done

# ============================ CHECK (T1) ===================================
if [ "$SUBCMD" = "check" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "tnsping connectivity test (read-only)"
  if ! command -v tnsping >/dev/null 2>&1; then
    echo "ERROR: tnsping not found on PATH." >&2
    log_event "$SKILL" "tns-check" "$TIER" false fail code="$EX_CONNECT" -- "tnsping not found"; exit "$EX_CONNECT"
  fi
  if [ -n "$ALIAS" ]; then
    TNS_ADMIN="$TNS_ADMIN_DIR" tnsping "$ALIAS" || true
  else
    echo "[info] tnsnames.ora: $TNSNAMES" >&2
    if [ -f "$TNSNAMES" ]; then
      grep -Eo '^[A-Za-z0-9_.]+[[:space:]]*=' "$TNSNAMES" | sed 's/[[:space:]]*=//' | while read -r a; do
        [ -n "$a" ] && { echo "--- tnsping $a ---" >&2; TNS_ADMIN="$TNS_ADMIN_DIR" tnsping "$a" || true; }
      done
    else
      echo "[info] no tnsnames.ora present at $TNSNAMES" >&2
    fi
  fi
  log_event "$SKILL" "tns-check" "$TIER" false ok -- "tnsping connectivity checked"
  exit "$EX_OK"
fi

# ============================ T2 setup =====================================
TIER="T2"
require_dry_run "${ORIG_ARGS[@]}"

valid_ident() { printf '%s' "$1" | grep -Eq '^[A-Za-z][A-Za-z0-9_.]{0,127}$'; }
valid_port()  { printf '%s' "$1" | grep -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

backup_file() {
  local f="$1"
  if [ -f "$f" ]; then
    local bak="$f.bak.$(date -u +%Y%m%dT%H%M%SZ)"
    cp -p "$f" "$bak"
    echo "[info] backed up $f -> $bak" >&2
  fi
}

# ---------------------------- ADD-ALIAS ------------------------------------
if [ "$SUBCMD" = "add-alias" ]; then
  TASK="tns-add-alias"
  print_banner "$TIER" "REVERSIBLE" "ensure tnsnames alias $ALIAS ; --dry-run default ; --execute to act"
  [ -z "$ALIAS" ] || [ -z "$HOSTNM" ] || [ -z "$SERVICE" ] && {
    if [ -z "$ALIAS" ] || [ -z "$HOSTNM" ] || [ -z "$SERVICE" ]; then
      echo "ERROR: --alias, --host and --service are required for add-alias." >&2
      log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing alias/host/service"; exit "$EX_USAGE"
    fi
  }
  valid_ident "$ALIAS" || { echo "ERROR: --alias '$ALIAS' invalid." >&2; exit "$EX_USAGE"; }
  valid_port  "$PORT"  || { echo "ERROR: --port '$PORT' invalid (1-65535)." >&2; exit "$EX_USAGE"; }
  case "$PROTOCOL" in TCP|TCPS) : ;; *) echo "ERROR: --protocol must be TCP or TCPS." >&2; exit "$EX_USAGE" ;; esac

  read -r -d '' DESIRED <<EOF || true
$ALIAS =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = $PROTOCOL)(HOST = $HOSTNM)(PORT = $PORT))
    (CONNECT_DATA = (SERVER = DEDICATED)(SERVICE_NAME = $SERVICE))
  )
EOF

  already_present() {
    [ -f "$TNSNAMES" ] || return 1
    grep -q "^$ALIAS[[:space:]]*=" "$TNSNAMES" 2>/dev/null || return 1
    grep -Eq "HOST[[:space:]]*=[[:space:]]*$HOSTNM\b" "$TNSNAMES" 2>/dev/null || return 1
    grep -Eq "PORT[[:space:]]*=[[:space:]]*$PORT\b" "$TNSNAMES" 2>/dev/null || return 1
    grep -Eq "SERVICE_NAME[[:space:]]*=[[:space:]]*$SERVICE\b" "$TNSNAMES" 2>/dev/null || return 1
    return 0
  }

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] tnsnames.ora target: $TNSNAMES -----" >&2
    echo "----- [dry-run] would ensure this alias exists: -----" >&2
    printf '%s\n' "$DESIRED" >&2
    if already_present; then
      echo "(idempotent: alias '$ALIAS' already defined identically -> no-op)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" -- "dry-run: already present"
    else
      log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" -- "dry-run preview; --execute to add alias"
    fi
    exit "$EX_OK"
  fi

  tns_writable() { mkdir -p "$TNS_ADMIN_DIR" 2>/dev/null && [ -w "$TNS_ADMIN_DIR" ]; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "TNS_ADMIN dir writable" -- tns_writable; then exit "$EX_PRECHECK"; fi

  if already_present; then
    log_event "$SKILL" "$TASK" "$TIER" false noop alias="$ALIAS" -- "alias already present (idempotent no-op)"
    exit "$EX_OK"
  fi

  backup_file "$TNSNAMES"
  # Drop any prior block for this alias (replace, not duplicate).
  if [ -f "$TNSNAMES" ]; then
    awk -v n="$ALIAS" '
      $0 ~ "^"n" *=" {skip=1}
      skip && /^[A-Za-z0-9_.]+ *=/ && $0 !~ "^"n" *=" {skip=0}
      !skip {print}
    ' "$TNSNAMES" > "$TNSNAMES.tmp" && mv "$TNSNAMES.tmp" "$TNSNAMES"
  fi
  {
    printf '\n# --- alias %s managed by oracle-dba provisioning (%s) ---\n' "$ALIAS" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '%s\n' "$DESIRED"
  } >> "$TNSNAMES"

  # Postcheck: tnsping resolves the alias (best-effort; descriptor present is the hard check).
  tns_postcheck() { grep -q "^$ALIAS[[:space:]]*=" "$TNSNAMES"; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "alias $ALIAS present in tnsnames.ora" -- tns_postcheck; then exit "$EX_POSTCHECK"; fi
  if command -v tnsping >/dev/null 2>&1; then
    TNS_ADMIN="$TNS_ADMIN_DIR" tnsping "$ALIAS" >/dev/null 2>&1 && echo "[info] tnsping $ALIAS OK" >&2 || echo "[warn] tnsping $ALIAS did not resolve (listener/service may be down)" >&2
  fi
  log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" host="$HOSTNM" port="$PORT" -- "tnsnames alias ensured"
  exit "$EX_OK"
fi

# ---------------------------- SET-SQLNET -----------------------------------
if [ "$SUBCMD" = "set-sqlnet" ]; then
  TASK="tns-set-sqlnet"
  print_banner "$TIER" "REVERSIBLE" "set sqlnet.ora parameter $SQLNET_KEY ; --dry-run default ; --execute to act"
  if [ -z "$SQLNET_KEY" ] || [ -z "$SQLNET_VAL" ]; then
    echo "ERROR: --key and --value are required for set-sqlnet." >&2
    log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_USAGE" -- "missing --key/--value"; exit "$EX_USAGE"
  fi
  printf '%s' "$SQLNET_KEY" | grep -Eq '^[A-Za-z][A-Za-z0-9_.]{0,127}$' || { echo "ERROR: --key '$SQLNET_KEY' invalid." >&2; exit "$EX_USAGE"; }

  already_set() {
    [ -f "$SQLNET" ] || return 1
    grep -Eiq "^[[:space:]]*$SQLNET_KEY[[:space:]]*=[[:space:]]*$SQLNET_VAL[[:space:]]*$" "$SQLNET" 2>/dev/null
  }

  if [ "$ODB_DRY_RUN" = true ]; then
    echo "----- [dry-run] sqlnet.ora target: $SQLNET -----" >&2
    echo "----- [dry-run] would ensure: $SQLNET_KEY = $SQLNET_VAL -----" >&2
    if already_set; then
      echo "(idempotent: already set to this value -> no-op)" >&2
      log_event "$SKILL" "$TASK" "$TIER" true noop key="$SQLNET_KEY" -- "dry-run: already set"
    else
      log_event "$SKILL" "$TASK" "$TIER" true noop key="$SQLNET_KEY" -- "dry-run preview; --execute to set sqlnet param"
    fi
    exit "$EX_OK"
  fi

  tns_writable() { mkdir -p "$TNS_ADMIN_DIR" 2>/dev/null && [ -w "$TNS_ADMIN_DIR" ]; }
  if ! precheck "$SKILL" "$TASK" "$TIER" "TNS_ADMIN dir writable" -- tns_writable; then exit "$EX_PRECHECK"; fi

  if already_set; then
    log_event "$SKILL" "$TASK" "$TIER" false noop key="$SQLNET_KEY" -- "sqlnet param already set (idempotent no-op)"
    exit "$EX_OK"
  fi

  backup_file "$SQLNET"
  # Remove any prior line for this key, then append.
  if [ -f "$SQLNET" ]; then
    grep -Eiv "^[[:space:]]*$SQLNET_KEY[[:space:]]*=" "$SQLNET" > "$SQLNET.tmp" && mv "$SQLNET.tmp" "$SQLNET"
  fi
  printf '%s = %s\n' "$SQLNET_KEY" "$SQLNET_VAL" >> "$SQLNET"

  sqlnet_postcheck() { already_set; }
  if ! postcheck "$SKILL" "$TASK" "$TIER" "$SQLNET_KEY = $SQLNET_VAL persisted" -- sqlnet_postcheck; then exit "$EX_POSTCHECK"; fi
  log_event "$SKILL" "$TASK" "$TIER" false ok key="$SQLNET_KEY" -- "sqlnet.ora parameter set"
  exit "$EX_OK"
fi
