<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER job + run-detail report (self-executes freely)

.DESCRIPTION
  Scheduler job monitoring (L1). Queries DBA_SCHEDULER_JOBS,
  DBA_SCHEDULER_RUNNING_JOBS, DBA_SCHEDULER_JOB_RUN_DETAILS and
  DBA_SCHEDULER_PROGRAMS via the SQLcl saved connection dba_ai_conn (wallet-backed).
  Read-only: no DBMS_SCHEDULER mutation, no DML.

  Runs on Oracle 19c and 23ai, Enterprise Edition (single_instance + Data Guard).
  Idempotent by nature (read-only). Behaviour-equivalent to check_scheduler_jobs.sh.
  A "broken job" or "failed run" finding is reported (and logged) but does NOT fail
  the script; use the KEYVAL metrics for downstream alerting.

.PARAMETER MaxBroken
  Finding if BROKEN job count exceeds this (default 0 - any BROKEN job is a finding).
.PARAMETER MaxFailedRuns
  Finding if FAILED/ERROR/STOPPED runs in 24h exceed this (default 0).
#>
# TIER: T1 | OBSERVE | read-only scheduler job status report
[CmdletBinding()]
param(
    [int]$MaxBroken = 0,
    [int]$MaxFailedRuns = 0,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'jobs'
$Task  = 'scheduler-job-monitor-l1'
$Tier  = 'T1'

# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'scheduler_job_status.sql'

if ($Help) {
    Write-Host "Usage: check_scheduler_jobs.ps1 [-MaxBroken N] [-MaxFailedRuns N]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only scheduler job status report'

if (-not (Test-Path -LiteralPath $SqlFile)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $script:EX_GENERAL } -Msg "missing SQL: $SqlFile"
    exit $script:EX_GENERAL
}

# Precheck: instance reachable via the saved connection (read-only probe).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
    $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
    if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Msg 'collecting scheduler job status (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'scheduler status query failed'
    exit $rc
}

Write-Output $reportText

function Get-KeyVal([string]$Text, [string]$Key) {
    $m = [regex]::Matches($Text, "KEYVAL $([regex]::Escape($Key))=([^\s]+)")
    if ($m.Count -gt 0) { return $m[$m.Count - 1].Groups[1].Value }
    return $null
}

$broken   = Get-KeyVal $reportText 'broken_jobs'
$disabled = Get-KeyVal $reportText 'disabled_jobs'
$running  = Get-KeyVal $reportText 'running_jobs'
$failed24 = Get-KeyVal $reportText 'failed_runs_24h'
$withfail = Get-KeyVal $reportText 'jobs_with_failures'

if ($broken)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'broken_jobs' -Value $broken }
if ($disabled) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'disabled_jobs' -Value $disabled }
if ($running)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'running_jobs' -Value $running }
if ($failed24) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_runs_24h' -Value $failed24 }
if ($withfail) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'jobs_with_failures' -Value $withfail }

function Test-Num([string]$v) {
    if ([string]::IsNullOrEmpty($v) -or $v -eq 'NULL') { return $false }
    return ($v -match '^[0-9]+$')
}

$findings = 0
if ((Test-Num $broken) -and ([int]$broken -gt $MaxBroken)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'broken_jobs'; count = $broken; threshold = $MaxBroken } `
        -Msg 'BROKEN scheduler jobs exceed threshold'
    $findings++
}
if ((Test-Num $failed24) -and ([int]$failed24 -gt $MaxFailedRuns)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'failed_runs_24h'; count = $failed24; threshold = $MaxFailedRuns } `
        -Msg 'FAILED job runs in last 24h exceed threshold'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'scheduler status report complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'scheduler status report complete; no threshold findings'
}

exit $script:EX_OK
