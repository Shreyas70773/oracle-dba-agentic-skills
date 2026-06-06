# TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act
#
# Database shutdown / decommission - orderly PARK (L2) for Oracle 19c & 23ai, EE,
# single_instance / Data Guard, on-prem. Behaviour-equivalent to park_database.sh.
#
# What it does (REVERSIBLE "park", NOT a drop):
#   * Cleanly stops the instance with SHUTDOWN IMMEDIATE (single_instance) or
#     `srvctl stop database -o immediate` (when -UseSrvctl). The DB is left intact
#     on disk and can be restarted with STARTUP / `srvctl start database`.
#   * Optionally disables auto-restart (-DisableAutostart) via `srvctl disable
#     database`; OS-service/oratab cases are documented in
#     references\runbooks.md#park.
#   * Precheck via dba_ai_conn runs sql/shutdown_readiness.sql, which fails CLOSED
#     when this is a PRIMARY with valid standbys AND many active sessions.
#   * Idempotency: if the instance is already DOWN -> noop (exit 0).
#   * Dry-run is DEFAULT: prints the exact shutdown command, changes nothing.
#
# WHY T2 (not T3): a clean SHUTDOWN IMMEDIATE is reversible (STARTUP brings it back;
#   no data removed). DROP DATABASE / deleting datafiles / removing the Grid
#   resource are T3 runbook actions -> references\runbooks.md#decommission and
#   #secure-destruction.
#
# Auth: the SHUTDOWN needs SYSDBA via LOCAL OS authentication only
#   (`sqlplus / as sysdba` or `srvctl`), never a password on argv. The read-only
#   precheck uses the wallet-backed dba_ai_conn (never SYS/SYSTEM).
#
# Usage:
#   .\park_database.ps1 [-DbUniqueName NAME] [-UseSrvctl] [-DisableAutostart] [-Execute]
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 5 dryrun-guard,
#   7 postcheck, 8 secret.

[CmdletBinding()]
param(
    [string]$DbUniqueName,
    [switch]$UseSrvctl,
    [switch]$DisableAutostart,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'decommission'
$Task  = 'park-database'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'orderly shutdown/park (reversible) ; --dry-run default ; --execute to act'

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

if ($UseSrvctl -and -not $DbUniqueName) {
    [Console]::Error.WriteLine('ERROR: -UseSrvctl requires -DbUniqueName NAME.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'srvctl without db-unique-name'
    exit $script:EX_USAGE
}

# Build the exact stop command(s) we will run / preview.
if ($UseSrvctl) {
    $StopCmd = "srvctl stop database -db $DbUniqueName -o immediate"
    if ($DisableAutostart) { $StopCmd += " ; srvctl disable database -db $DbUniqueName" }
} else {
    $StopCmd = "sqlplus -s / as sysdba <<EOF ... SHUTDOWN IMMEDIATE; ... EOF"
}

# ---- idempotency: is the instance already down? (probe via dba_ai_conn) ----
# Connect-Db emits SQL text AND returns its rc as the LAST pipeline element; take
# the last value as the scalar rc (a bare assignment would capture the whole array).
$probeRc = $script:EX_OK
try { $probeRc = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT status FROM v`$instance;")[-1] }
catch { $probeRc = $script:EX_CONNECT }
if ($probeRc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('[noop] instance not reachable via dba_ai_conn (already parked/down).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop -Msg 'instance already down; idempotent no-op'
    exit $script:EX_OK
}

# ---- DRY-RUN path ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] readiness precheck (read-only) -----')
    (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/shutdown_readiness.sql" | Out-String) | ForEach-Object { [Console]::Error.WriteLine($_) }
    [Console]::Error.WriteLine('----- [dry-run] stop command that WOULD run -----')
    [Console]::Error.WriteLine($StopCmd)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ use_srvctl = $UseSrvctl.IsPresent } -Msg 'dry-run preview; --execute to shut down'
    exit $script:EX_OK
}

# ---- EXECUTE path ----
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'shutdown readiness (DG-aware)' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/shutdown_readiness.sql")[-1]
    if ($crc -ne $script:EX_OK) { throw "precheck rc=$crc" }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ use_srvctl = $UseSrvctl.IsPresent } -Msg 'starting orderly shutdown/park'

$stopRc = 0
if ($UseSrvctl) {
    if (-not (Get-Command srvctl -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: srvctl not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'srvctl missing'
        exit $script:EX_GENERAL
    }
    & srvctl stop database -db $DbUniqueName -o immediate
    $stopRc = $LASTEXITCODE
    if ($stopRc -eq 0 -and $DisableAutostart) {
        & srvctl disable database -db $DbUniqueName
        $stopRc = $LASTEXITCODE
    }
} else {
    if (-not (Get-Command sqlplus -ErrorAction SilentlyContinue)) {
        [Console]::Error.WriteLine('ERROR: sqlplus not found on PATH.')
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'sqlplus missing'
        exit $script:EX_GENERAL
    }
    # Local OS-auth SYSDBA only; no password anywhere.
    $sp = "WHENEVER SQLERROR EXIT FAILURE`nSET HEADING OFF FEEDBACK OFF`nSHUTDOWN IMMEDIATE;`nEXIT;`n"
    $spOut = $sp | & sqlplus -s '/ as sysdba' 2>&1
    $stopRc = $LASTEXITCODE
    ($spOut | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
}

if ($stopRc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; rc = $stopRc } -Msg 'shutdown/park failed'
    exit $script:EX_GENERAL
}

# ---- Postcheck: instance must now be UNREACHABLE (down). ----
$postRc = $script:EX_OK
try { $postRc = @(Connect-Db -Skill $Skill -Task $Task -Sql "SELECT status FROM v`$instance;")[-1] }
catch { $postRc = $script:EX_CONNECT }
if ($postRc -eq $script:EX_OK) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK } -Msg 'instance still reachable after shutdown'
    exit $script:EX_POSTCHECK
}

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'park_rc' -Value '0'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ disabled_autostart = $DisableAutostart.IsPresent } -Msg 'database parked (cleanly shut down); reversible via STARTUP/srvctl start'
exit $script:EX_OK
