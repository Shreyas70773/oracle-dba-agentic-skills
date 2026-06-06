<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | requires --dry-run preview (default) ; --execute to act

.DESCRIPTION
  Custom metric / threshold tuning (L2, automation=Partial). Reads/sets an alerting threshold
  in config/thresholds.conf which the check scripts consume as defaults. Editing is reversible
  (old value shown; timestamped .bak kept), so T2: DRY-RUN BY DEFAULT — no -Execute means
  preview only. The "Partial" part: choosing the right value is human judgement (baseline
  first); this automates the safe APPLY and the read-out, not the decision. Idempotent: setting
  a key to its current value is a noop. Thresholds only — never credentials (guarded).
  Behaviour-equivalent to tune_thresholds.sh.

.PARAMETER List     Print all current thresholds and exit.
.PARAMETER Key      Threshold key to read or set.
.PARAMETER Value    New numeric value to set for -Key (omit to just read).
.PARAMETER Execute  Apply the change (default: dry-run preview).
#>
# TIER: T2 | REVERSIBLE | threshold tuning (dry-run default; -Execute to write)
[CmdletBinding()]
param(
    [switch]$List,
    [string]$Key = '',
    [string]$Value = '',
    [switch]$Execute,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'threshold-tuning-l2'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$ConfFile = Join-Path (Resolve-Path "$PSScriptRoot/../config").Path 'thresholds.conf'

if ($Help) {
    Write-Host "Usage: tune_thresholds.ps1 [-List] [-Key KEY] [-Value N] [-Execute]"
    Write-Host "  T2: dry-run is the DEFAULT. Thresholds only; never credentials."
    exit $script:EX_OK
}

if (-not (Test-Path -LiteralPath $ConfFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing config: $ConfFile"
    exit $script:EX_GENERAL
}

$argv = @(); if ($Execute) { $argv += '--execute' } else { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'threshold tuning (dry-run default; -Execute to write)'

function Get-Conf {
    Get-Content -LiteralPath $ConfFile | Where-Object { $_ -match '^[A-Za-z0-9_]+=' }
}
function Get-Val([string]$k) {
    foreach ($line in Get-Conf) {
        $parts = $line -split '=', 2
        if ($parts[0] -eq $k) { return $parts[1] }
    }
    return $null
}

if ($List) {
    Get-Conf | ForEach-Object { Write-Output $_ }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
        -Extra @{ action = 'list' } -Msg 'listed current thresholds (read-only)'
    exit $script:EX_OK
}

if (-not $Key) { Write-Error 'ERROR: -Key (or -List) required'; exit $script:EX_USAGE }
if ($Key -match '[^A-Za-z0-9_]') { Write-Error 'ERROR: -Key must be alnum/underscore'; exit $script:EX_USAGE }

try {
    Assert-NoPlaintextSecret -Args @($Key, $Value)
} catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_SECRET } -Msg 'refused: plaintext secret in arguments'
    exit $script:EX_SECRET
}

$current = Get-Val $Key

if (-not $Value) {
    if ($null -eq $current) {
        [Console]::Error.WriteLine("$Key is not set in $ConfFile")
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
            -Extra @{ action = 'get'; key = $Key; value = 'unset' } -Msg 'threshold not set'
    } else {
        Write-Output "$Key=$current"
        Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome ok `
            -Extra @{ action = 'get'; key = $Key; value = $current } -Msg 'current threshold value'
    }
    exit $script:EX_OK
}

if ($Value -notmatch '^[0-9]+(\.[0-9]+)?$') { Write-Error 'ERROR: -Value must be numeric'; exit $script:EX_USAGE }

if ($current -eq $Value) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome noop `
        -Extra @{ key = $Key; value = $Value } -Msg 'threshold already at desired value (noop)'
    exit $script:EX_OK
}

if ($script:ODB_DRY_RUN) {
    $shownOld = if ($null -ne $current) { $current } else { '<unset>' }
    [Console]::Error.WriteLine("[dry-run] would set ${Key}: '$shownOld' -> '$Value' in $ConfFile")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop `
        -Extra @{ key = $Key; old = $shownOld; new = $Value; action = 'set_preview' } `
        -Msg 'dry-run: previewed threshold change; pass -Execute to write'
    exit $script:EX_OK
}

# -Execute: back up, then apply.
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
Copy-Item -LiteralPath $ConfFile -Destination "$ConfFile.bak.$stamp" -Force

$lines = Get-Content -LiteralPath $ConfFile
if ($null -ne $current) {
    $out = $lines | ForEach-Object {
        if ($_ -match '^[A-Za-z0-9_]+=' -and (($_ -split '=', 2)[0] -eq $Key)) { "$Key=$Value" } else { $_ }
    }
} else {
    $out = $lines + "$Key=$Value"
}
Set-Content -LiteralPath $ConfFile -Value $out -Encoding utf8

$newNow = Get-Val $Key
if ($newNow -ne $Value) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_POSTCHECK; key = $Key } -Msg 'postcheck: threshold not persisted'
    exit $script:EX_POSTCHECK
}

$shownOld = if ($null -ne $current) { $current } else { 'unset' }
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ key = $Key; old = $shownOld; new = $Value; action = 'set' } -Msg 'threshold updated (backup .bak kept; reversible)'
exit $script:EX_OK
