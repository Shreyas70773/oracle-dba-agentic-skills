<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only archived-redo generation rate monitor (self-executes freely)

.DESCRIPTION
  Archive log generation rate monitoring (L1). Runs sql/archivelog_rate.sql through the
  SQLcl saved connection dba_ai_conn (wallet-backed). Read-only over V$ARCHIVED_LOG /
  V$LOG_HISTORY. Surfaces per-hour and last-1h redo volume for alerting.
  Behaviour-equivalent to check_archivelog_rate.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER MaxGb1h
  Flag when archived redo in the last hour exceeds this many GB (default 20).
#>
# TIER: T1 | OBSERVE | read-only archive log rate report
[CmdletBinding()]
param(
    [double]$MaxGb1h = 20,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'archivelog-rate-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'archivelog_rate.sql'

if ($Help) {
    Write-Host "Usage: check_archivelog_rate.ps1 [-MaxGb1h N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only archive log rate report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ max_gb_1h = $MaxGb1h } -Msg 'collecting archive log rate (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'archive log rate query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}
function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL' -or $v -eq 'NA') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$gb1h       = Get-KeyVal $reportText 'arch_gb_last_1h'
$gb24h      = Get-KeyVal $reportText 'arch_gb_last_24h'
$switches1h = Get-KeyVal $reportText 'log_switches_last_1h'

if (Test-Num $gb1h)       { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'arch_gb_last_1h' -Value $gb1h }
if (Test-Num $gb24h)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'arch_gb_last_24h' -Value $gb24h }
if (Test-Num $switches1h) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'log_switches_last_1h' -Value $switches1h }

$findings = 0
if ((Test-Num $gb1h) -and ([double]$gb1h -gt $MaxGb1h)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'archivelog_rate_high'; gb = $gb1h; threshold = $MaxGb1h } `
        -Msg 'archived redo in last hour exceeds threshold; check for runaway DML / reorg and FRA/DG impact'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'archive log rate report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'archive log rate report complete; within thresholds'
}

exit $script:EX_OK
