<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only Windows Task Scheduler / scheduled-job inventory + run-outcome scan

.DESCRIPTION
  Cron job monitoring (L1), Windows edition. The OS-side complement to scheduler
  job monitoring: inspects the host job scheduler (Windows Task Scheduler) and the
  oracle-dba job output logs to surface scheduled-OS-job failures (the .ps1
  wrappers run under Task Scheduler). HOST work; cannot go through SQLcl MCP, so it
  is a script. Purely read-only. Behaviour-equivalent to check_cron_jobs.sh.

  What it does (no mutation, ever):
    1. Enumerates scheduled tasks under the \OracleDBA\ folder (configurable),
       reporting each task's last result and last run time. Counts them.
    2. Scans the oracle-dba log root (C:/ProgramData/oracle-dba/logs) for recent
       structured log lines with outcome=fail|blocked within a lookback window.
    3. Emits KEYVAL metrics + threshold findings (non-fatal) for alerting.

  Does NOT require a database connection (watches the host scheduler + logs), so it
  works even when the DB is down.

.PARAMETER LookbackHours
  Scan log lines from the last N hours (default 24).
.PARAMETER MaxFailures
  Finding if outcome=fail|blocked lines in window exceed this (default 0).
.PARAMETER LogRoot
  oracle-dba structured-log root to scan (default C:/ProgramData/oracle-dba/logs).
.PARAMETER TaskPath
  Task Scheduler folder to enumerate (default \OracleDBA\).
#>
# TIER: T1 | OBSERVE | read-only Task Scheduler / scheduled-job status scan
[CmdletBinding()]
param(
    [int]$LookbackHours = 24,
    [int]$MaxFailures = 0,
    [string]$LogRoot = 'C:/ProgramData/oracle-dba/logs',
    [string]$TaskPath = '\OracleDBA\',
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'jobs'
$Task  = 'cron-job-monitor-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

if ($Help) {
    Write-Host "Usage: check_cron_jobs.ps1 [-LookbackHours N] [-MaxFailures N] [-LogRoot DIR] [-TaskPath \OracleDBA\]"
    Write-Host "  Read-only (T1). No DB connection required. No credentials accepted on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only Task Scheduler / scheduled-job status scan'
Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
    -Extra @{ lookback_h = $LookbackHours } -Msg 'scanning Task Scheduler + oracle-dba logs (read-only)'

# --- 1. Scheduled task inventory ---------------------------------------------
Write-Output '=== Scheduled tasks (Task Scheduler) ==='
$taskCount = 0
$taskFailures = 0
try {
    $tasks = Get-ScheduledTask -TaskPath $TaskPath -ErrorAction Stop
    foreach ($t in $tasks) {
        $taskCount++
        $info = $null
        try { $info = $t | Get-ScheduledTaskInfo -ErrorAction Stop } catch {}
        $last = if ($info) { $info.LastTaskResult } else { 'NA' }
        $when = if ($info) { $info.LastRunTime } else { 'NA' }
        # LastTaskResult 0 = success; 0x41301 (267009) = currently running.
        if ($info -and $info.LastTaskResult -ne 0 -and $info.LastTaskResult -ne 267009) {
            $taskFailures++
        }
        Write-Output ("  {0}{1}  state={2}  lastResult={3}  lastRun={4}" -f $t.TaskPath, $t.TaskName, $t.State, $last, $when)
    }
    if ($taskCount -eq 0) { Write-Output "  (no tasks found under $TaskPath)" }
} catch {
    Write-Output "  (Task Scheduler folder $TaskPath not present or not accessible: $($_.Exception.Message))"
}
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'scheduled_tasks' -Value $taskCount
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'task_last_result_failures' -Value $taskFailures

# --- 2. Recent scheduled-run failures in oracle-dba structured logs ----------
Write-Output ''
Write-Output "=== Recent oracle-dba job-run failures (last ${LookbackHours}h, outcome=fail|blocked) ==="
$failCount = 0
if (Test-Path -LiteralPath $LogRoot) {
    $cutoff = (Get-Date).AddHours(-1 * $LookbackHours)
    $logs = Get-ChildItem -LiteralPath $LogRoot -Recurse -Filter '*.log' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $cutoff }
    foreach ($lf in $logs) {
        $matches = Select-String -LiteralPath $lf.FullName -Pattern 'outcome=(fail|blocked)' -ErrorAction SilentlyContinue
        foreach ($m in $matches) {
            Write-Output ("  {0}: {1}" -f $lf.Name, $m.Line)
            $failCount++
        }
    }
} else {
    Write-Output "  (log root $LogRoot not present yet; no scheduled runs recorded)"
}
Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'scheduled_failures' -Value $failCount

# --- Findings ----------------------------------------------------------------
$findings = 0
if ($failCount -gt $MaxFailures) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'scheduled_failures'; count = $failCount; threshold = $MaxFailures } `
        -Msg 'scheduled job-run failures exceed threshold'
    $findings++
}
if ($taskFailures -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'task_last_result_failures'; count = $taskFailures } `
        -Msg 'scheduled tasks with non-zero LastTaskResult'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'cron job scan complete WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'cron job scan complete; no threshold findings'
}

exit $script:EX_OK
