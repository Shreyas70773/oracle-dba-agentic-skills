#!/usr/bin/env bash
# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Diagnostic data collection via AHF / TFA (L2). Runs Oracle Autonomous Health
# Framework's tfactl diagcollect (or the legacy tfactl) to gather alert logs, traces,
# incident packages, ASM/CRS logs and OS data into a single zip for an SR / RCA.
#
# Why T2 (reversible): a diagnostic collection only READS logs and WRITES an output
# zip to a repository directory — it changes nothing in the database or its config.
# It is gated at T2 (dry-run default) anyway because it is resource-intensive (can be
# I/O / CPU heavy on a busy box) and produces artifacts that must be handled per data
# governance. The collection is reversible: delete the output zip.
#
# Host operation: AHF/TFA is a host CLI and CANNOT go through SQLcl MCP (restrict
# level 4 = no host commands). Intended to later front a guarded oracle-dba-ops MCP
# tool. No DB credentials used (tfactl runs as the AHF/grid/root install owner).
#
# Idempotent: if a collection for the same --incident already exists in the output
# repo for today (matching tag), it no-ops rather than re-collecting.
#
# Runs on Oracle 19c and 23ai, EE (single_instance + Data Guard). AHF is the modern
# name (>= 19c); falls back to tfactl if ahf is not on PATH.
#
# Usage:
#   collect_diagnostics.sh --incident INC0012345 [--since "4h"] [--components DB,ASM,CRS] [--execute]
#   collect_diagnostics.sh --incident INC0012345                 # dry-run preview (default)
#
# Exit codes: see _common conventions.

set -euo pipefail

SKILL="incident"
TASK="collect-diagnostics-ahf"
TIER="T2"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=/dev/null
. "$SCRIPT_DIR/../../_common/scripts/lib.sh"

OUTDIR="${ODB_AHF_REPO:-$ODB_LOG_ROOT/$SKILL/diag}"
INCIDENT=""
SINCE="4h"
COMPONENTS=""

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") --incident <ID> [--since <Nh|Nd>] [--components <CSV>] [--outdir <dir>] [--execute]
  --incident <ID>     Incident/ticket id; tags the collection zip (e.g. INC0012345).
  --since <Nh|Nd>     Look-back window for logs/traces (default $SINCE). e.g. 4h, 1d.
  --components <CSV>   Optional AHF/TFA components (e.g. DB,ASM,CRS,OS). Default: all.
  --outdir <dir>      Output repository for the zip (default $OUTDIR).
  --execute           Run the collection. Without it: dry-run preview only (DEFAULT).
  --dry-run           Force preview (default).
  --help              Show this help.
Host op (ahf/tfactl); no DB credentials. Reversible (delete the output zip).
EOF
}

ORIG_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --incident)   INCIDENT="${2:?value required}"; shift 2 ;;
    --since)      SINCE="${2:?value required}"; shift 2 ;;
    --components) COMPONENTS="${2:?value required}"; shift 2 ;;
    --outdir)     OUTDIR="${2:?value required}"; shift 2 ;;
    --execute|--dry-run) shift ;;
    --help|-h)    usage; exit "$EX_OK" ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage; exit "$EX_USAGE" ;;
  esac
done

if [ -z "$INCIDENT" ]; then
  echo "ERROR: --incident <ID> is required (tags the collection)." >&2
  log_event "$SKILL" "$TASK" "$TIER" "${ODB_DRY_RUN:-true}" fail code="$EX_USAGE" -- "missing --incident"
  exit "$EX_USAGE"
fi
if ! printf '%s' "$INCIDENT" | grep -Eq '^[A-Za-z0-9._-]{3,64}$'; then
  echo "ERROR: --incident '$INCIDENT' is not a valid ticket id." >&2
  exit "$EX_USAGE"
fi
if ! printf '%s' "$SINCE" | grep -Eq '^[0-9]{1,4}[hHdD]$'; then
  echo "ERROR: --since '$SINCE' must look like 4h or 1d." >&2
  exit "$EX_USAGE"
fi
if [ -n "$COMPONENTS" ] && ! printf '%s' "$COMPONENTS" | grep -Eq '^[A-Za-z]+(,[A-Za-z]+)*$'; then
  echo "ERROR: --components must be a comma-separated list of names." >&2
  exit "$EX_USAGE"
fi

require_dry_run "${ORIG_ARGS[@]}"
print_banner "$TIER" REVERSIBLE "AHF/TFA diagcollect for $INCIDENT (since $SINCE) ; --dry-run default"

# Locate the AHF/TFA CLI: prefer 'ahf' (modern), fall back to 'tfactl'.
have() { command -v "$1" >/dev/null 2>&1; }
TFA_BIN=""
if have ahf; then TFA_BIN="ahf"; elif have tfactl; then TFA_BIN="tfactl"; fi
if [ -z "$TFA_BIN" ]; then
  echo "ERROR: neither 'ahf' nor 'tfactl' found on PATH. Install/locate Autonomous Health Framework." >&2
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" fail code="$EX_GENERAL" -- "AHF/TFA CLI not found"
  exit "$EX_GENERAL"
fi

mkdir -p "$OUTDIR" 2>/dev/null || true
TODAY="$(date -u +%Y%m%d)"
TAG="${INCIDENT}_${TODAY}"

# Idempotency: a collection tagged for this incident+day already present -> no-op.
if ls "$OUTDIR"/*"$TAG"* >/dev/null 2>&1; then
  log_event "$SKILL" "$TASK" "$TIER" "$ODB_DRY_RUN" noop incident="$INCIDENT" tag="$TAG" -- "diagnostics for this incident already collected today; no-op"
  echo "(existing collection found in $OUTDIR matching $TAG — no-op)" >&2
  exit "$EX_OK"
fi

# Build the diagcollect command (ahf and tfactl share the 'diagcollect' verb).
DC_ARGS=(diagcollect -last "$SINCE" -tag "$TAG" -z "${TAG}.zip" -repository "$OUTDIR")
if [ -n "$COMPONENTS" ]; then
  # tfactl uses -database/-crs/... flags; the generic '-component' form is broadly accepted.
  DC_ARGS+=(-components "$COMPONENTS")
fi

if [ "$ODB_DRY_RUN" = true ]; then
  echo "----- [dry-run] would collect diagnostics via $TFA_BIN:" >&2
  echo "    $TFA_BIN ${DC_ARGS[*]}" >&2
  echo "(reversible: delete the resulting zip in $OUTDIR; idempotent: re-running today no-ops)" >&2
  log_event "$SKILL" "$TASK" "$TIER" true noop incident="$INCIDENT" tag="$TAG" tool="$TFA_BIN" -- "dry-run preview; --execute to collect"
  exit "$EX_OK"
fi

log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" tag="$TAG" tool="$TFA_BIN" -- "starting AHF/TFA diagcollect"
set +e
"$TFA_BIN" "${DC_ARGS[@]}"
crc=$?
set -e
if [ "$crc" -ne 0 ]; then
  log_event "$SKILL" "$TASK" "$TIER" false fail code="$crc" incident="$INCIDENT" -- "diagcollect failed (rc=$crc)"
  exit "$EX_GENERAL"
fi

# Postcheck: a zip matching the tag now exists in the repository.
diag_postcheck() { ls "$OUTDIR"/*"$TAG"* >/dev/null 2>&1; }
if ! postcheck "$SKILL" "$TASK" "$TIER" "collection zip present in repo" -- diag_postcheck; then
  exit "$EX_POSTCHECK"
fi

ZIP="$(ls -1t "$OUTDIR"/*"$TAG"* 2>/dev/null | head -1)"
emit_metric "$SKILL" "$TASK" "$TIER" false diag_collected 1
log_event "$SKILL" "$TASK" "$TIER" false ok incident="$INCIDENT" tag="$TAG" zip="${ZIP:-unknown}" -- "diagnostics collected; attach to SR / RCA"
echo "Collection complete: ${ZIP:-see $OUTDIR}" >&2
exit "$EX_OK"
