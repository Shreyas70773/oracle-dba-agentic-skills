# TIER: T2 | REVERSIBLE | ADR trace/log purge ; requires --dry-run preview (default) ; --execute to act
#
# purge_trace_logs.ps1 - Purge old diagnostic TRACE / incident / alert-log files from
# the Automatic Diagnostic Repository (ADR) using the SUPPORTED 'adrci' utility
# (PURGE ... -age <minutes>). Behaviour-equivalent to purge_trace_logs.sh. This is a
# HOST/OS operation (file cleanup under diag/...) so it CANNOT go through SQLcl MCP
# (restrict level 4 = no host commands); it runs as a generated script and is a
# candidate to later front the custom guarded "oracle-dba-ops" MCP. Sources lib.ps1.
#
# WHY T2 (reversible / low-blast-radius): adrci PURGE only removes diagnostic files
# OLDER than the retention age; it never touches the database or current incidents.
# --dry-run (default) shows the ADR homes + retention policy and the intended purge,
# changing nothing. Idempotent: nothing past the age -> PURGE removes nothing (noop).
#
# Tunables (env-overridable; NEVER credentials):
#   ODB_ADRCI_BIN        adrci binary (default 'adrci' on PATH)
#   ODB_TRACE_AGE_DAYS   purge TRACE/CDUMP older than N days   (default 30)
#   ODB_ALERT_AGE_DAYS   purge ALERT/INCIDENT older than N days(default 90)
#   ODB_ADR_HOME         optional: restrict to a single ADR home path (default: all homes)
#
# Usage:
#   .\purge_trace_logs.ps1 [-TraceAgeDays N] [-AlertAgeDays N] [-AdrHome PATH] [-Execute] [-DryRun] [-Help]
#
# Exit codes: 0 ok/noop, 2 usage, 3 precheck, 4 connect(adrci missing), 5 dry-run guard,
#             7 postcheck, 8 secret. (see _common conventions.md)

[CmdletBinding()]
param(
    [int]$TraceAgeDays = $(if ($env:ODB_TRACE_AGE_DAYS) { [int]$env:ODB_TRACE_AGE_DAYS } else { 30 }),
    [int]$AlertAgeDays = $(if ($env:ODB_ALERT_AGE_DAYS) { [int]$env:ODB_ALERT_AGE_DAYS } else { 90 }),
    [string]$AdrHome   = $(if ($env:ODB_ADR_HOME) { $env:ODB_ADR_HOME } else { '' }),
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'routine-maintenance'
$Task  = 'purge-trace-logs'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$AdrciBin = if ($env:ODB_ADRCI_BIN) { $env:ODB_ADRCI_BIN } else { 'adrci' }

if ($Help) {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 28 |
        ForEach-Object { $_ -replace '^#\s?','' }
    exit $script:EX_OK
}
if ($TraceAgeDays -lt 0 -or $AlertAgeDays -lt 0) {
    [Console]::Error.WriteLine('ERROR: ages must be non-negative integers (days).')
    exit $script:EX_USAGE
}

Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'adrci age-based trace/log purge ; --dry-run default, --execute to act'

if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv

# Guard: an -AdrHome that smells like a credential is refused.
if ($AdrHome -match '.+/.+@' -or $AdrHome -match '(?i)password=') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in -AdrHome'
    exit $script:EX_SECRET
}

if (-not (Get-Command $AdrciBin -ErrorAction SilentlyContinue)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail `
        -Extra @{ code = $script:EX_CONNECT } -Msg "adrci binary '$AdrciBin' not found"
    exit $script:EX_CONNECT
}

$TraceAgeMin = $TraceAgeDays * 1440
$AlertAgeMin = $AlertAgeDays * 1440

function Get-AdrciScript {
    param([string]$Body)
    if ($AdrHome) { return "SET HOMEPATH $AdrHome`n$Body" }
    return "SET HOME *`n$Body"   # iterate all homes
}

function Invoke-Adrci {
    param([string]$Body)
    $script = Get-AdrciScript -Body $Body
    $out = ($script | & $AdrciBin 'exec=' 2>&1)
    $rc  = $LASTEXITCODE
    ($out | Out-String) | Invoke-OdbRedact | ForEach-Object { [Console]::Error.WriteLine($_) }
    return $rc
}

$PurgeBody = @"
PURGE -age $TraceAgeMin -type TRACE;
PURGE -age $TraceAgeMin -type CDUMP;
PURGE -age $AlertAgeMin -type ALERT;
PURGE -age $AlertAgeMin -type INCIDENT;
"@

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
    -Extra @{ trace_age_days = $TraceAgeDays; alert_age_days = $AlertAgeDays; home = $(if ($AdrHome) { $AdrHome } else { 'ALL' }) } `
    -Msg 'computed ADR purge plan'

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('[dry-run] ADR homes in scope (adrci SHOW HOMES):')
    [void](Invoke-Adrci -Body 'SHOW HOMES;')
    [Console]::Error.WriteLine('[dry-run] retention policy (adrci SHOW CONTROL):')
    [void](Invoke-Adrci -Body 'SHOW CONTROL;')
    [Console]::Error.WriteLine('[dry-run] would run (age in minutes), changing NOTHING:')
    [Console]::Error.WriteLine($PurgeBody)
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Msg 'dry-run: printed ADR homes/policy + intended PURGE; changed nothing'
    exit $script:EX_OK
}

# precheck: at least one ADR home is visible to adrci before we purge.
$rc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ADR home(s) visible to adrci' -ScriptBlock {
    $out = (Get-AdrciScript -Body 'SHOW HOMES;') | & $AdrciBin 'exec=' 2>&1 | Out-String
    if ($out -notmatch '(?i)(diag|ADR Home)') { throw 'no ADR home visible' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

[Console]::Error.WriteLine('[execute] purging ADR diagnostics older than retention...')
if ((Invoke-Adrci -Body $PurgeBody) -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg 'adrci PURGE failed'
    exit $script:EX_GENERAL
}

# postcheck: adrci still reports a valid home (purge did not corrupt ADR).
$rc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'ADR still reports home(s) after purge' -ScriptBlock {
    $out = (Get-AdrciScript -Body 'SHOW HOMES;') | & $AdrciBin 'exec=' 2>&1 | Out-String
    if ($out -notmatch '(?i)(diag|ADR Home)') { throw 'no ADR home after purge' }
}
if ($rc -ne $script:EX_OK) { exit $rc }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'adr_purge_done' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ trace_age_days = $TraceAgeDays; alert_age_days = $AlertAgeDays } -Msg 'ADR trace/log purge complete'
exit $script:EX_OK
