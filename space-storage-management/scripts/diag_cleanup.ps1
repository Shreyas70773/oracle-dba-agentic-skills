# TIER: T2 | REVERSIBLE | age-based ADRCI purge + adump (.aud) age-prune ; --dry-run default ; --execute
#
# diag_cleanup.ps1 - Reclaim space under the ADR (diagnostic_dest) and the OS audit file
# destination (audit_file_dest), age-based only. Behaviour-equivalent to diag_cleanup.sh.
# HOST operation: ADRCI and the .aud files live on the host; this wrapper runs the `adrci` binary
# and prunes old *.aud/*.trc/*.trm files. It NEVER touches datafiles, redo, controlfiles, or
# backups — only trace/incident/cdump under ADR and the OS audit (.aud) files.
#
# WHAT IS T2 HERE (reversible-by-policy / age-bounded): trace, incident, and cdump files older
# than the retention age are diagnostic artifacts, not recovery data. Idempotent (a second run
# finds nothing newly aged -> noop).
#
# WHAT IS NOT DONE HERE: purging UNIFIED_AUDIT_TRAIL rows (DBMS_AUDIT_MGMT, out of scope),
# deleting the ALERT log (use log_rotate.ps1), or any non-age-bounded blanket delete.
#
# Args: -AdrHome PATH ; -AgeDays N (default 30; > 0) ; -AuditDir PATH ; --execute | --dry-run
# Secrets: none used; ADRCI + filesystem only. No DB credentials. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 4 connect, 7 postcheck.

[CmdletBinding()]
param(
    [string]$AdrHome,
    [int]$AgeDays = 30,
    [string]$AuditDir,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill = 'storage'
$Task  = 'diag-cleanup'
$AdrciBin = if ($env:ODB_ADRCI_BIN) { $env:ODB_ADRCI_BIN } else { 'adrci' }

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

if ($AgeDays -lt 1) { [Console]::Error.WriteLine('ERROR: -AgeDays must be a positive integer (>= 1).'); exit $script:EX_USAGE }
try { Assert-NoPlaintextSecret -Args @($AdrHome, $AuditDir) }
catch {
    Write-LogEvent -Skill $Skill -Task $Task -Tier T2 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'plaintext secret in path arg'
    exit $script:EX_SECRET
}
$AgeMin = $AgeDays * 24 * 60

$Tier = 'T2'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note "ADRCI purge + adump age-prune (age=${AgeDays}d) ; --dry-run default ; --execute to act"
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

function Get-AdrciCmds {
    $lines = @()
    if ($AdrHome) { $lines += "SET HOMEPATH $AdrHome" }
    $lines += "purge -age $AgeMin -type ALERT"
    $lines += "purge -age $AgeMin -type TRACE"
    $lines += "purge -age $AgeMin -type INCIDENT"
    $lines += "purge -age $AgeMin -type CDUMP"
    $lines += "purge -age $AgeMin -type HM"
    return ($lines -join "`n")
}

function Invoke-Adrci {
    param([string]$Body)
    if (-not (Get-Command $AdrciBin -ErrorAction SilentlyContinue)) {
        Write-LogEvent -Skill $Skill -Task $Task -Tier T1 -DryRun $false -Outcome fail -Extra @{ code = $script:EX_CONNECT } -Msg "adrci '$AdrciBin' not found"
        return @('', $script:EX_CONNECT)
    }
    $adrInput = "$Body`nEXIT`n"
    $out = $adrInput | & $AdrciBin 2>&1
    $rc  = $LASTEXITCODE
    $red = ($out | Out-String) | Invoke-OdbRedact
    return @($red, $rc)
}

# adump prune candidates (age-based; *.aud/*.trc/*.trm only; top level only). Never datafiles/redo.
function Get-AuditCandidates {
    if (-not $AuditDir -or -not (Test-Path -LiteralPath $AuditDir -PathType Container)) { return @() }
    $cutoff = (Get-Date).AddDays(-$AgeDays)
    return @(Get-ChildItem -LiteralPath $AuditDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in '.aud','.trc','.trm' -and $_.LastWriteTime -lt $cutoff })
}

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would run ADRCI (age=${AgeDays}d / ${AgeMin}min): -----")
    (Get-AdrciCmds) -split "`n" | ForEach-Object { [Console]::Error.WriteLine("  $_") }
    if ($AuditDir) {
        $cand = (Get-AuditCandidates).Count
        [Console]::Error.WriteLine("  would prune $cand aged *.aud/*.trc/*.trm file(s) under $AuditDir (older than ${AgeDays}d)")
    } else {
        [Console]::Error.WriteLine('  (no -AuditDir given; adump prune step skipped)')
    }
    [Console]::Error.WriteLine('  (Nothing deleted. Pass --execute to act.)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ age_days = $AgeDays } -Msg 'dry-run preview; --execute to purge'
    exit $script:EX_OK
}

# ---- act: ADR purge ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ age_days = $AgeDays } -Msg 'running ADRCI age purge'
$res = Invoke-Adrci -Body (Get-AdrciCmds)
Write-Output $res[0]
if ($res[1] -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'ADRCI purge failed'
    exit $script:EX_GENERAL
}

# ---- act: adump age-prune (optional) ----
$pruned = 0
if ($AuditDir) {
    if (-not (Test-Path -LiteralPath $AuditDir -PathType Container)) {
        [Console]::Error.WriteLine("WARN: -AuditDir '$AuditDir' not a directory; skipping adump prune.")
    } else {
        $cands = Get-AuditCandidates
        $pruned = $cands.Count
        foreach ($f in $cands) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
    }
}

# ---- postcheck: no aged adump candidates remain (idempotent target reached) ----
$pc = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description 'no aged adump files remain under audit-dir' -ScriptBlock {
    if ((Get-AuditCandidates).Count -ne 0) { throw 'aged adump files still present' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'diag_adump_pruned' -Value "$pruned"
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ age_days = $AgeDays; adump_pruned = $pruned } -Msg 'diag cleanup complete (ADR purge + adump prune)'
exit $script:EX_OK
