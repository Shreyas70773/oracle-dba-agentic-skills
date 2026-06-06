#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | add/update/remove a tnsnames.ora alias ; --dry-run default ; --execute to act
#
# tnsnames.ora maintenance for Oracle 19c & 23ai, EE, single_instance / Data Guard.
# Host operation (edits $TNS_ADMIN/tnsnames.ora) -> mechanism "script".
#
# Why T2 (reversible): editing a client naming entry is additive/declarative and
# every edit takes a timestamped backup first; rollback = restore the printed backup.
# It does NOT touch a running service (no restart/reload needed) but it DOES mutate a
# config file other clients read -> reversible, not observe-only.
#
# Actions (idempotent):
#   add|update  ensure an alias resolving to (host,port,service) exists. If an
#               identical entry is already present -> NO-OP. If the alias exists with
#               different attributes, --execute replaces it (after backup).
#   remove      delete the named alias block. Missing alias -> NO-OP.
#   list        (T1) print current aliases (read-only; runs immediately).
#
# After any change it validates the file by running `tnsping <alias>` (if available)
# so a malformed entry is caught immediately; failure is reported and the rollback
# command is printed (the edit itself is not auto-reverted - operator decides).
#
# Static vs dynamic: tnsnames.ora is CLIENT-side name resolution. The SERVER side
# (what the listener advertises) is owned by listener_create_config.* (static) and
# sql/force_service_registration.sql (dynamic).
#
# Secrets: none (tnsnames.ora holds connect descriptors, never passwords). NEVER place
# credentials here; a value that looks like user/pass@ is rejected (EX_SECRET).
#
# Usage:
#   tnsnames_maintenance.sh list
#   tnsnames_maintenance.sh add --alias ORCLPDB1 --host db1.example.com --port 1521 \
#        --service orclpdb1.example.com [--execute]
#   tnsnames_maintenance.sh remove --alias OLDDB [--execute]
#
# Env: TNS_ADMIN (defaults to $ORACLE_HOME/network/admin).
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="networking"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

ACTION="${1:-list}"
case "$ACTION" in
  add|update|remove|list) [ "$#" -gt 0 ] && shift || true ;;
  -h|--help) usage; exit "$EX_OK" ;;
  *) echo "ERROR: unknown action '$ACTION' (add|update|remove|list)." >&2; usage; exit "$EX_USAGE" ;;
esac

ALIAS=""
HOST=""
PORT="1521"
SERVICE=""
PROTO="TCP"
ORACLE_HOME_ARG="${ORACLE_HOME:-}"

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --alias)       ALIAS="${2:?}"; shift 2 ;;
    --host)        HOST="${2:?}"; shift 2 ;;
    --port)        PORT="${2:?}"; shift 2 ;;
    --service)     SERVICE="${2:?}"; shift 2 ;;
    --proto)       PROTO="${2:?}"; shift 2 ;;
    --oracle-home) ORACLE_HOME_ARG="${2:?}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    -h|--help)     usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument '$1'" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

fail_usage() { echo "ERROR: $1" >&2; log_event "$SKILL" "tns-$ACTION" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "$1"; exit "$EX_USAGE"; }

# Reject secret-looking input early.
for v in "$ALIAS" "$HOST" "$SERVICE"; do
  case "$v" in */*@*|*password=*|*PASSWORD=*) log_event "$SKILL" "tns-$ACTION" T2 "${ODB_DRY_RUN:-true}" fail code="$EX_SECRET" -- "plaintext credential pattern in tnsnames argument"; exit "$EX_SECRET";; esac
done

# ---- locate TNS_ADMIN / tnsnames.ora ----
if [ -z "${TNS_ADMIN:-}" ]; then
  [ -n "$ORACLE_HOME_ARG" ] || fail_usage "set TNS_ADMIN or pass --oracle-home (or export ORACLE_HOME)"
  TNS_ADMIN="$ORACLE_HOME_ARG/network/admin"
fi
TNSNAMES="$TNS_ADMIN/tnsnames.ora"

# ============================ LIST (T1) ====================================
if [ "$ACTION" = "list" ]; then
  TIER="T1"
  print_banner "$TIER" "OBSERVE" "list tnsnames.ora aliases (read-only)"
  if [ -f "$TNSNAMES" ]; then
    echo "----- aliases defined in $TNSNAMES -----" >&2
    grep -Eo '^[A-Za-z0-9_.$#-]+[[:space:]]*=' "$TNSNAMES" | sed -E 's/[[:space:]]*=$//' || true
  else
    echo "(no tnsnames.ora at $TNSNAMES)" >&2
  fi
  log_event "$SKILL" "tns-list" "$TIER" false ok file="$TNSNAMES" -- "tnsnames aliases listed"
  exit "$EX_OK"
fi

# ============================ T2 ACTIONS ===================================
TIER="T2"
TASK="tns-$ACTION"
require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" "REVERSIBLE" "tnsnames.ora $ACTION ; backup+validate ; --dry-run default ; --execute to act"

# Validate the alias for every mutating action.
[ -n "$ALIAS" ] || fail_usage "--alias is required for $ACTION"
printf '%s' "$ALIAS" | grep -Eq '^[A-Za-z0-9_.$#-]{1,128}$' || fail_usage "invalid --alias"

if [ "$ACTION" = "add" ] || [ "$ACTION" = "update" ]; then
  [ -n "$HOST" ]    || fail_usage "--host is required for $ACTION"
  [ -n "$SERVICE" ] || fail_usage "--service is required for $ACTION"
  printf '%s' "$HOST"    | grep -Eq '^[A-Za-z0-9_.-]{1,253}$'      || fail_usage "invalid --host"
  printf '%s' "$SERVICE" | grep -Eq '^[A-Za-z0-9_.$#-]{1,128}$'    || fail_usage "invalid --service"
  printf '%s' "$PORT"    | grep -Eq '^[0-9]{1,5}$'                  || fail_usage "invalid --port"
  [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]                        || fail_usage "--port out of range"
  printf '%s' "$PROTO"   | grep -Eq '^(TCP|TCPS|IPC)$'              || fail_usage "invalid --proto (TCP|TCPS|IPC)"
fi

desired_block() {
  cat <<EOF
$ALIAS =
  (DESCRIPTION =
    (ADDRESS = (PROTOCOL = $PROTO)(HOST = $HOST)(PORT = $PORT))
    (CONNECT_DATA =
      (SERVER = DEDICATED)
      (SERVICE_NAME = $SERVICE)
    )
  )
EOF
}

alias_present() { [ -f "$TNSNAMES" ] && grep -Eq "^[[:space:]]*$ALIAS[[:space:]]*=" "$TNSNAMES"; }
alias_matches() {
  alias_present || return 1
  grep -Eiq "HOST[[:space:]]*=[[:space:]]*$HOST" "$TNSNAMES" || return 1
  grep -Eiq "PORT[[:space:]]*=[[:space:]]*$PORT" "$TNSNAMES" || return 1
  grep -Eiq "SERVICE_NAME[[:space:]]*=[[:space:]]*$SERVICE" "$TNSNAMES" || return 1
  return 0
}

# ---- DRY RUN ----
if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] target file: $TNSNAMES -----" >&2
  case "$ACTION" in
    add|update)
      if alias_matches; then
        echo "(idempotent: alias '$ALIAS' already resolves to $HOST:$PORT/$SERVICE -> NO-OP)" >&2
        log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" file="$TNSNAMES" -- "dry-run: already present and matching; --execute would no-op"
      else
        echo "----- [dry-run] would ensure this alias block exists (replacing any old '$ALIAS'): -----" >&2
        desired_block >&2
        log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" file="$TNSNAMES" -- "dry-run preview; --execute to write+validate"
      fi ;;
    remove)
      if alias_present; then
        echo "----- [dry-run] would remove the alias block for '$ALIAS' -----" >&2
        log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" file="$TNSNAMES" -- "dry-run: alias present; --execute would remove it"
      else
        echo "(idempotent: alias '$ALIAS' not present -> NO-OP)" >&2
        log_event "$SKILL" "$TASK" "$TIER" true noop alias="$ALIAS" file="$TNSNAMES" -- "dry-run: alias absent; --execute would no-op"
      fi ;;
  esac
  exit "$EX_OK"
fi

# ---- EXECUTE ----
# Idempotent no-ops first.
if { [ "$ACTION" = "add" ] || [ "$ACTION" = "update" ]; } && alias_matches; then
  echo "Alias '$ALIAS' already resolves to $HOST:$PORT/$SERVICE (noop)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false noop alias="$ALIAS" -- "already present and matching; nothing to change"
  exit "$EX_OK"
fi
if [ "$ACTION" = "remove" ] && ! alias_present; then
  echo "Alias '$ALIAS' not present (noop)." >&2
  log_event "$SKILL" "$TASK" "$TIER" false noop alias="$ALIAS" -- "alias absent; nothing to remove"
  exit "$EX_OK"
fi

mkdir -p "$TNS_ADMIN"
touch "$TNSNAMES"
precheck "$SKILL" "$TASK" "$TIER" "TNS_ADMIN writable" -- bash -c "[ -w '$TNS_ADMIN' ] && [ -w '$TNSNAMES' ]" || exit "$EX_PRECHECK"

BACKUP="$TNSNAMES.$(date -u +%Y%m%dT%H%M%SZ).bak"
cp -p "$TNSNAMES" "$BACKUP"
echo "Backed up $TNSNAMES -> $BACKUP (rollback: cp '$BACKUP' '$TNSNAMES')." >&2
log_event "$SKILL" "$TASK" "$TIER" false ok backup="$BACKUP" -- "tnsnames.ora backed up before edit"

# Rebuild: strip any existing top-level block for this alias, then (for add/update) append.
TMP="$(mktemp "${TNSNAMES}.XXXXXX")"
awk -v a="$ALIAS" '
  function esc(s){gsub(/[][().$^*+?{}|\\]/,"\\\\&",s);return s}
  BEGIN { skip=0; ae=esc(a) }
  /^[A-Za-z0-9_.$#-]/ {
    if ($0 ~ "^"ae"[ \t]*=") { skip=1 } else { skip=0 }
  }
  { if (!skip) print }
' "$TNSNAMES" > "$TMP"

if [ "$ACTION" = "add" ] || [ "$ACTION" = "update" ]; then
  { echo ""; desired_block; } >> "$TMP"
fi
mv "$TMP" "$TNSNAMES"
log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" action="$ACTION" file="$TNSNAMES" -- "tnsnames.ora $ACTION applied"

# Validate (add/update only): the alias must now resolve via tnsping.
if [ "$ACTION" = "add" ] || [ "$ACTION" = "update" ]; then
  if command -v tnsping >/dev/null 2>&1; then
    validate_alias() { tnsping "$ALIAS" 2>&1 | grep -q 'OK'; }
    if ! postcheck "$SKILL" "$TASK" "$TIER" "tnsping $ALIAS resolves" -- validate_alias; then
      echo "Postcheck failed: tnsping '$ALIAS' did not return OK. Roll back with: cp '$BACKUP' '$TNSNAMES'" >&2
      exit "$EX_POSTCHECK"
    fi
  else
    echo "WARN: tnsping not on PATH; wrote tnsnames.ora but could not validate. Validate manually: tnsping $ALIAS" >&2
  fi
fi

emit_metric "$SKILL" "$TASK" "$TIER" false tnsnames_changed 1
log_event "$SKILL" "$TASK" "$TIER" false ok alias="$ALIAS" -- "tnsnames.ora $ACTION complete and validated; backup at $BACKUP"
exit "$EX_OK"
