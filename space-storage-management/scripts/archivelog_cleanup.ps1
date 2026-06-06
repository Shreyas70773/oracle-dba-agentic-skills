# TIER: T2 | REVERSIBLE | RMAN crosscheck + DELETE of archived logs WITHIN retention/applied/backed-up only ; --dry-run default ; --execute
#
# archivelog_cleanup.ps1 - Reclaim archived-redo space safely via RMAN. Behaviour-equivalent
# to archivelog_cleanup.sh. HOST operation: RMAN runs on the host (it cannot go through the
# SQLcl MCP server, which is host-restricted), so this wrapper shells to `rman target /` with
# OS authentication only (no credentials on argv/env; output redacted via Invoke-OdbRedact).
# The read-only sql/archivelog_status.sql is the safety PRECHECK and runs through the
# wallet-backed dba_ai_conn.
#
# WHAT IS T2 HERE (reversible / within retention): CROSSCHECK ARCHIVELOG ALL (read-only catalog
# sync), DELETE EXPIRED ARCHIVELOG ALL (removes only catalog rows for files already gone), and
# DELETE ARCHIVELOG ALL ... BACKED UP 1 TIMES COMPLETED BEFORE 'SYSDATE-<days>' gated so it only
# ever targets logs already applied to every required standby AND already backed up.
#
# WHAT IS NOT DONE HERE (escalates to T3): deleting archived logs NOT yet applied to a standby
# or NOT yet backed up, or any FORCE delete outside the retention policy. The wrapper REFUSES
# and points at references/runbooks.md (a human + approval token handle that).
#
# Args: -BeforeDays N (default 1; > 0) ; --execute | --dry-run
# Secrets: OS auth only; wallet for any cataloged credential. No plaintext.
# Stable across Oracle 19c & 23ai EE. Exit: 0 ok/noop, 2 usage, 3 precheck, 4 connect, 6 approval, 7 postcheck.

[CmdletBinding()]
param(
    [int]$BeforeDays = 1,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [switch]$SkipAppliedCheck,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"

$Skill   = 'storage'
$Task    = 'archivelog-cleanup'
$SqlDir  = (Resolve-Path "$PSScriptRoot/../sql").Path
$Runbook = 'references/runbooks.md#datafile-segment-shrink'   # space-reclamation escalation lives in runbooks

$RmanBin     = if ($env:ODB_RMAN_BIN) { $env:ODB_RMAN_BIN } else { 'rman' }
$RmanConnect = if ($env:ODB_RMAN_CONNECT) { $env:ODB_RMAN_CONNECT } else { 'target /' }  # OS auth only; never a literal password

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 22 |
        ForEach-Object { $_ -replace '^#\s?','' }
}
if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }
if ($Rest -contains '--skip-applied-check') { $SkipAppliedCheck = $true }

$Tier = 'T2'
Write-Banner -Tier $Tier -Class 'REVERSIBLE' -Note 'RMAN crosscheck + bounded archivelog delete ; --dry-run default ; --execute to act'
$argv = @(); if ($Execute) { $argv += '--execute' }; if ($DryRun) { $argv += '--dry-run' }
Require-DryRun -Argv $argv | Out-Null

# The applied/backed-up safety gate cannot be disabled here (forced deletes are T3).
if ($SkipAppliedCheck) {
    [Console]::Error.WriteLine('ERROR: the applied/backed-up safety gate cannot be disabled; use the T3 runbook for forced deletes.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome blocked -Extra @{ code = $script:EX_APPROVAL } -Msg "refused: --skip-applied-check; see $Runbook"
    exit $script:EX_APPROVAL
}

if ($BeforeDays -lt 1) {
    [Console]::Error.WriteLine('ERROR: -BeforeDays must be a positive integer (>= 1).')
    exit $script:EX_USAGE
}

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

# ---- precheck (read-only safety gate via dba_ai_conn): nothing unapplied-to-standby or unbacked ----
# archivelog_status.sql emits KEYVAL arch_not_applied_to_standby=N and arch_unbacked_on_disk=N.
function Test-Gate {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlDir/archivelog_status.sql" | Out-String)
    $notApplied = 0; $unbacked = 0
    $m1 = [regex]::Match($out, 'KEYVAL arch_not_applied_to_standby=([0-9]+)')
    if ($m1.Success) { $notApplied = [int]$m1.Groups[1].Value }
    $m2 = [regex]::Match($out, 'KEYVAL arch_unbacked_on_disk=([0-9]+)')
    if ($m2.Success) { $unbacked = [int]$m2.Groups[1].Value }
    [Console]::Error.WriteLine("[gate] arch_not_applied_to_standby=$notApplied arch_unbacked_on_disk=$unbacked")
    if ($notApplied -ne 0 -or $unbacked -ne 0) { throw 'unapplied/unbacked archivelogs present' }
}
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'no unapplied-to-standby / unbacked archivelogs' -ScriptBlock { Test-Gate }
if ($pc -ne $script:EX_OK) {
    [Console]::Error.WriteLine('REFUSED: some archived logs are not yet applied to a standby and/or not yet backed up.')
    [Console]::Error.WriteLine("Deleting those is T3 - follow $Runbook with an approval token. This wrapper will not delete them.")
    exit $script:EX_PRECHECK
}

# RMAN command bodies. CROSSCHECK + DELETE EXPIRED are catalog-only/safe. The dated DELETE is
# bounded to applied+backed-up logs by the gate above and by BACKED UP 1 TIMES.
$rmanPreview = @"
CROSSCHECK ARCHIVELOG ALL;
LIST ARCHIVELOG ALL COMPLETED BEFORE 'SYSDATE-$BeforeDays';
"@
$rmanExecute = @"
CROSSCHECK ARCHIVELOG ALL;
DELETE NOPROMPT EXPIRED ARCHIVELOG ALL;
DELETE NOPROMPT ARCHIVELOG ALL BACKED UP 1 TIMES TO DEVICE TYPE DISK COMPLETED BEFORE 'SYSDATE-$BeforeDays';
"@

# ---- dry-run preview ----
if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine('----- [dry-run] would run on the host via RMAN (target /): -----')
    $rmanExecute -split "`n" | Where-Object { $_ -ne '' } | ForEach-Object { [Console]::Error.WriteLine("  $_") }
    [Console]::Error.WriteLine('  (Preview lists candidate logs; nothing is deleted. Pass --execute to act.)')
    $res = Invoke-Rman -Body $rmanPreview
    Write-Output $res[0]
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ before_days = $BeforeDays } -Msg 'dry-run preview; --execute to delete'
    exit $script:EX_OK
}

# ---- act ----
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ before_days = $BeforeDays } -Msg 'running RMAN crosscheck + bounded delete'
$res = Invoke-Rman -Body $rmanExecute
Write-Output $res[0]
if ($res[1] -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL } -Msg 'RMAN archivelog cleanup failed'
    exit $script:EX_GENERAL
}

# ---- postcheck: re-run the gate; still safe (no unapplied/unbacked introduced) ----
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'post: still no unapplied/unbacked archivelogs' -ScriptBlock { Test-Gate }
if ($pc -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'archivelog_cleanup' -Value '1'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ before_days = $BeforeDays } -Msg 'archivelog cleanup complete (within retention/applied/backed-up)'
exit $script:EX_OK
