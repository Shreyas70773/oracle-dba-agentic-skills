# TIER: T2 | REVERSIBLE | RMAN reclaim of FRA space WITHIN the retention policy only ; --dry-run default ; --execute
#
# fra_reclaim.ps1 - Reclaim Fast Recovery Area (FRA) space safely via RMAN. Behaviour-equivalent
# to fra_reclaim.sh. HOST operation: RMAN runs on the host (it cannot go through the SQLcl MCP
# server, which is host-restricted), so this wrapper shells to `rman target /` with OS
# authentication only (no credentials on argv/env; output redacted via Invoke-OdbRedact). The
# read-only sql/fra_usage.sql is the safety PRECHECK and runs through the wallet-backed dba_ai_conn.
#
# WHAT IS T2 HERE (reversible / within retention): CROSSCHECK of backups+archivelogs (catalog
# sync), DELETE EXPIRED (catalog-only rows for files already gone), and DELETE NOPROMPT OBSOLETE
# (removes only what the CONFIGURED RETENTION POLICY marks obsolete — never recovery-required).
#
# WHAT IS NOT DONE HERE (escalates to T3): forcing deletion of files still required for recovery
# or for standby apply, lowering retention to make more files obsolete, deleting datafiles/redo,
# or any unguarded delete on the FRA path. The wrapper REFUSES; a human + approval token + runbook
# handle that.
#
# Args: --execute | --dry-run   (dry-run is DEFAULT: previews via REPORT OBSOLETE, deletes nothing)
# Secrets: OS auth only; wallet for any cataloged credential. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 7 postcheck.

[CmdletBinding()]
param(
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill   = 'storage'
$Task    = 'fra-reclaim'
$SqlDir  = (Resolve-Path "$PSScriptRoot/../sql").Path
$Runbook = 'references/runbooks.md#datafile-segment-shrink'

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanConnect = if ($env:ODB_RMAN_CONNECT) { $env:ODB_RMAN_CONNECT } else { 'target /' }  # OS auth only; never a literal password

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 20 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$Tier = 'T2'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN FRA reclaim within retention ; --dry-run default ; --execute to act'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

# Run a block of SQL via rman target / (OS auth). Returns @(output, rc). Output redacted.
function Invoke-Rman {
    param([string]$Body)
    if (-not (Get-Command $RmanBin -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "rman '$RmanBin' not found"
        return @('', $script:EX_CONNECT)
    }
    $rmanInput = "$Body`nEXIT;`n"
    $connectArgs = $RmanConnect -split '\s+'
    $out = $rmanInput | & $RmanBin @connectArgs 2>&1
    $rc  = $LASTEXITCODE
    $red = ($out | Out-String) | Invoke-OdbRedact
    return @($red, $rc)
}

# ---- precheck (read-only via dba_ai_conn): FRA reclaimable signal is readable ----
$script:GateOut = ''
function Test-Gate {
    $script:GateOut = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/fra_usage.sql" | Out-String)
    $reclaim = '0'; $used = '0'
    $m1 = [regex]::Match($script:GateOut, 'KEYVAL fra_reclaimable_gb=([0-9.]+)')
    if ($m1.Success) { $reclaim = $m1.Groups[1].Value }
    $m2 = [regex]::Match($script:GateOut, 'KEYVAL fra_pct_used=([0-9.]+)')
    if ($m2.Success) { $used = $m2.Groups[1].Value }
    [Console]::Error.WriteLine("[gate] fra_reclaimable_gb=$reclaim fra_pct_used=$used")
    if ($script:GateOut -notmatch 'KEYVAL fra_reclaimable_gb=') { throw 'FRA accounting not readable' }
}
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'FRA accounting readable via dba_ai_conn' -ScriptBlock { Test-Gate }
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$reclaimGb = '0'
$mr = [regex]::Match($script:GateOut, 'KEYVAL fra_reclaimable_gb=([0-9.]+)')
if ($mr.Success) { $reclaimGb = $mr.Groups[1].Value }

$rmanPreview = @"
CROSSCHECK BACKUP;
CROSSCHECK ARCHIVELOG ALL;
REPORT OBSOLETE;
"@
$rmanExecute = @"
CROSSCHECK BACKUP;
CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED BACKUP;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
DELETE NOPROMPT OBSOLETE;
"@

function Test-Zero { param([string]$V) return ($V -match '^0(\.0+)?$' -or $V -match '^\.0+$') }

# ---- nothing reclaimable -> idempotent no-op ----
if (-not $script:ODB_DRY_RUN -and (Test-Zero $reclaimGb)) {
    [Console]::Error.WriteLine('NOOP: FRA reports 0 GB reclaimable; nothing to delete (idempotent).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ fra_reclaimable_gb = $reclaimGb } -Msg 'no reclaimable FRA space; idempotent no-op'
    exit $script:EX_OK
}

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would run on the host via RMAN (target /): -----')
    $rmanExecute -split "`n" | Where-Object { $_ -ne '' } | ForEach-Object { [Console]::Error.WriteLine("  $_") }
    [Console]::Error.WriteLine('  (Preview runs REPORT OBSOLETE only; nothing is deleted. Pass --execute to act.)')
    [Console]::Error.WriteLine("  fra_reclaimable_gb=$reclaimGb (per sql/fra_usage.sql)")
    $res = Invoke-Rman -Body $rmanPreview
    Write-Output $res[0]
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ fra_reclaimable_gb = $reclaimGb } -Msg 'dry-run preview; --execute to reclaim'
    exit $script:EX_OK
}

# ---- act ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ fra_reclaimable_gb = $reclaimGb } -Msg 'running RMAN FRA reclaim (within retention)'
$res = Invoke-Rman -Body $rmanExecute
Write-Output $res[0]
if ($res[1] -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'RMAN FRA reclaim failed'
    exit $script:EX_GENERAL
}

# ---- postcheck: FRA accounting still readable after reclaim ----
$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'FRA accounting readable after reclaim' -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/fra_usage.sql" | Out-String)
    if ($o -notmatch 'KEYVAL fra_reclaimable_gb=') { throw 'FRA accounting not readable after reclaim' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_reclaim' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ fra_reclaimable_gb = $reclaimGb } -Msg 'FRA reclaim complete (within retention)'
exit $script:EX_OK
