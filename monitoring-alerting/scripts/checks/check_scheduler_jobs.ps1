<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only DBMS_SCHEDULER / cron job failure monitor (self-executes freely)

.DESCRIPTION
  Scheduler / cron job failure monitoring (L1). Runs sql/scheduler_job_failures.sql through
  the SQLcl saved connection dba_ai_conn (wallet-backed). Read-only: reports broken/disabled
  jobs and failed runs. Does NOT enable, disable, drop, or re-run any job.
  Behaviour-equivalent to check_scheduler_jobs.sh. Runs on Oracle 19c and 23ai.

.PARAMETER LookbackHours
  Window analysed for failed runs in hours (default 24).
#>
# TIER: T1 | OBSERVE | read-only scheduler job-failure report
[CmdletBinding()]
param(
    [int]$LookbackHours = 24,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'scheduler-jobs-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'scheduler_job_failures.sql'

if ($Help) {
    Write-Host "Usage: check_scheduler_jobs.ps1 [-LookbackHours N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only scheduler job-failure report (last ${LookbackHours}h)"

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
    -Extra @{ lookback_hours = $LookbackHours } -Msg 'collecting scheduler job status (read-only)'

$sqlInput = "DEFINE LOOKBACK_HOURS=$LookbackHours`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'scheduler job query failed'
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
    return ($v -match '^[0-9]+$')
}

$broken     = Get-KeyVal $reportText 'scheduler_jobs_broken'
$disabled   = Get-KeyVal $reportText 'scheduler_jobs_disabled'
$runsFailed = Get-KeyVal $reportText 'scheduler_runs_failed_window'
$autotask   = Get-KeyVal $reportText 'autotask_failed_window'

if (Test-Num $broken)     { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'scheduler_jobs_broken' -Value $broken }
if (Test-Num $disabled)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'scheduler_jobs_disabled' -Value $disabled }
if (Test-Num $runsFailed) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'scheduler_runs_failed_window' -Value $runsFailed }
if (Test-Num $autotask)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'autotask_failed_window' -Value $autotask }

$findings = 0
function Test-Flag([string]$Name, [string]$Value) {
    if ((Test-Num $Value) -and ([int]$Value -gt 0)) {
        Write-LogEvent -Skill $script:Skill -Task $script:Task -Tier $script:Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = $Name; count = $Value } -Msg "$Name detected"
        return $true
    }
    return $false
}
if (Test-Flag 'scheduler_jobs_broken'        $broken)     { $findings++ }
if (Test-Flag 'scheduler_runs_failed_window' $runsFailed) { $findings++ }
if (Test-Flag 'autotask_failed_window'       $autotask)   { $findings++ }

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'scheduler report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'scheduler report complete; no failed/broken jobs in window'
}

exit $script:EX_OK
