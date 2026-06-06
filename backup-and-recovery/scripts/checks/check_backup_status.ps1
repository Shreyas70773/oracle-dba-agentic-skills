<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only RMAN backup job + status report (self-executes freely)

.DESCRIPTION
  Backup job monitoring & verification (L1). Queries V$RMAN_BACKUP_JOB_DETAILS,
  V$RMAN_STATUS, V$BACKUP_DATAFILE/REDOLOG and the FRA via the SQLcl saved
  connection dba_ai_conn (wallet-backed). Read-only: no RMAN mutation, no DML.

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
  Idempotent by nature (read-only). Behaviour-equivalent to check_backup_status.sh.
  A stale-backup / failed-job finding is reported and logged but does NOT fail the
  script; use the KEYVAL metrics for downstream alerting.

.PARAMETER MaxDbAgeHours
  Warn if newest datafile backup older than this many hours (default 26).
.PARAMETER MaxArchAgeHours
  Warn if newest archivelog backup older than this many hours (default 4).
#>
# TIER: T1 | OBSERVE | read-only backup status report
[CmdletBinding()]
param(
    [int]$MaxDbAgeHours = 26,
    [int]$MaxArchAgeHours = 4,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'backup'
$Task  = 'backup-status-l1'
$Tier  = 'T1'

# This script lives in scripts/checks/, so _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'backup_status.sql'

if ($Help) {
    Write-Host "Usage: check_backup_status.ps1 [-MaxDbAgeHours N] [-MaxArchAgeHours N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only backup status report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# Precheck: instance reachable via the saved connection (read-only probe).
# Capture Connect-Db's return code and throw on failure so an unreachable
# dba_ai_conn aborts at precheck (EX_PRECHECK), matching the .sh behaviour.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    # Connect-Db streams (redacted) output then returns its rc as the final value.
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'collecting RMAN backup status (read-only)'

# Run the report. Connect-Db emits redacted SQLcl output to the pipeline.
$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'backup status query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$dbAge      = Get-KeyVal $reportText 'last_db_backup_age_hours'
$archAge    = Get-KeyVal $reportText 'last_arch_backup_age_hours'
$failedJobs = Get-KeyVal $reportText 'failed_jobs_7d'
$fraPct     = Get-KeyVal $reportText 'fra_pct_used'

if ($dbAge)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'last_db_backup_age_hours' -Value $dbAge }
if ($archAge)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'last_arch_backup_age_hours' -Value $archAge }
if ($failedJobs) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_jobs_7d' -Value $failedJobs }
if ($fraPct)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'fra_pct_used' -Value $fraPct }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+(\.[0-9]+)?$')
}

$findings = 0
if ((Test-Num $dbAge) -and ([double]$dbAge -gt $MaxDbAgeHours)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'stale_db_backup'; age_hours = $dbAge; threshold = $MaxDbAgeHours } `
        -Msg 'newest datafile backup exceeds threshold'
    $findings++
}
if ((Test-Num $archAge) -and ([double]$archAge -gt $MaxArchAgeHours)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'stale_arch_backup'; age_hours = $archAge; threshold = $MaxArchAgeHours } `
        -Msg 'newest archivelog backup exceeds threshold'
    $findings++
}
if ((Test-Num $failedJobs) -and ([double]$failedJobs -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'failed_jobs'; count = $failedJobs } `
        -Msg 'RMAN jobs not COMPLETED in last 7d'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'backup status report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'backup status report complete; no threshold findings'
}

exit $script:EX_OK
