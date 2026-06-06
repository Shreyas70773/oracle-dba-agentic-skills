<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | change a DBMS_SCHEDULER job's repeat_interval (--dry-run default ; --execute to act)

.DESCRIPTION
  Job rescheduling (L1 task; mutating -> handled at T2 with dry-run default).
  Changes the repeat_interval of an existing DBMS_SCHEDULER job via the SQLcl saved
  connection dba_ai_conn (wallet). In-DB SQL routes through sql/reschedule_job.sql.
  Behaviour-equivalent to reschedule_job.sh. Reversible: re-run with the previous
  interval (the script logs the OLD interval first).

  Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
  IDEMPOTENT: if repeat_interval already equals -Interval, the SQL no-ops
  (state=already_set). Never drops or recreates the job.

.PARAMETER Owner
  Schema owning the job (required).
.PARAMETER Name
  Job name (required).
.PARAMETER Interval
  New repeat_interval / calendaring string, e.g. 'FREQ=DAILY;BYHOUR=2' (required).
#>
# TIER: T2 | REVERSIBLE | reschedule DBMS_SCHEDULER job
[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [string]$Interval,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'jobs'
$Task  = 'reschedule-job'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Write-Host "Usage: reschedule_job.ps1 -Owner OWNER -Name JOB -Interval 'CALENDAR_STRING' [--execute|--dry-run]"
    Write-Host "  T2: dry-run is the DEFAULT. Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
}

if ($Help) { Show-Usage; exit $script:EX_OK }
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'reschedule job repeat_interval ; --dry-run default ; --execute to act'

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Name -or -not $Interval) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Name and -Interval are all required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid owner/name identifier'
    exit $script:EX_USAGE
}
if ($Interval -match "['`"]" -or $Interval -match "`n") {
    [Console]::Error.WriteLine('ERROR: -Interval contains illegal characters (quotes/newline).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid interval string'
    exit $script:EX_USAGE
}

$Full = ("{0}.{1}" -f $Owner, $Name).ToUpper()

function Invoke-Reschedule {
    $sql = "DEFINE JOB_OWNER=$Owner`nDEFINE JOB_NAME=$Name`nDEFINE NEW_INTERVAL=$Interval`n@$SqlDir/reschedule_job.sql"
    return (Connect-Db -Skill $Skill -Task $Task -Sql $sql)
}

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would set repeat_interval of $Full to: $Interval -----")
    [Console]::Error.WriteLine('(idempotent: if it already equals that value, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ job = $Full } -Msg 'dry-run preview; --execute to reschedule'
    exit $script:EX_OK
}

# Precheck: job exists (read-only probe through dba_ai_conn).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "job $Full exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$Owner') AND job_name=UPPER('$Name');" | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'job not found' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$out = Invoke-Reschedule
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; job = $Full } -Msg 'reschedule failed'
    exit $script:EX_GENERAL
}

$mOld = [regex]::Match($outText, 'KEYVAL old_interval=(.*)')
if ($mOld.Success) {
    $oldInterval = $mOld.Groups[1].Value.Trim()
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full; rollback_interval = $oldInterval } -Msg 'OLD repeat_interval recorded for rollback'
}

if ($outText -notmatch 'reschedule_state=(changed|already_set)') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; job = $Full } -Msg 'reschedule postcheck failed'
    exit $script:EX_POSTCHECK
}

Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full } -Msg 'repeat_interval ensured; next_run_date recomputed. Rollback: re-run with the OLD interval'
exit $script:EX_OK
