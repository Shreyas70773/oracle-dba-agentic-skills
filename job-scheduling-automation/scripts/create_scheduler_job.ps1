<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | create a PL/SQL-block DBMS_SCHEDULER job (--dry-run default ; --execute to act)

.DESCRIPTION
  DBMS_SCHEDULER job creation (L2). Creates an in-DB PL/SQL-block job (job_type=
  PLSQL_BLOCK) via the SQLcl saved connection dba_ai_conn (wallet). In-DB SQL routes
  through sql/create_scheduler_job.sql. Behaviour-equivalent to create_scheduler_job.sh.

  Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
  IDEMPOTENT: existing owner.name -> no-op (state=exists); NEVER drops/recreates.
  The job runs as the connected schema user; no OS credential, no embedded password.
  Reversible: DISABLE then DROP_JOB (runbook #job-drop) to remove a fresh job.

.PARAMETER Owner     Schema to own the job (required).
.PARAMETER Name      Job name (required).
.PARAMETER Action    PL/SQL block / proc call, e.g. 'BEGIN my_pkg.run; END;' (required).
.PARAMETER Interval  repeat_interval / calendaring string (required).
.PARAMETER JobClass  Scheduler job class (default DEFAULT_JOB_CLASS).
.PARAMETER AutoDrop  TRUE|FALSE auto-drop on completion (default FALSE).
.PARAMETER Enabled   TRUE|FALSE enable after create (default TRUE).
.PARAMETER Comments  Free-text comment.
#>
# TIER: T2 | REVERSIBLE | create PL/SQL DBMS_SCHEDULER job
[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [string]$Action,
    [string]$Interval,
    [string]$JobClass = 'DEFAULT_JOB_CLASS',
    [string]$AutoDrop = 'FALSE',
    [string]$Enabled  = 'TRUE',
    [string]$Comments = 'created by oracle-dba-job-scheduling-automation',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'jobs'
$Task  = 'create-scheduler-job'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Write-Host "Usage: create_scheduler_job.ps1 -Owner OWNER -Name JOB -Action 'PLSQL' -Interval 'CAL' [opts] [--execute]"
    Write-Host "  T2: dry-run is the DEFAULT. SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'create PL/SQL scheduler job ; --dry-run default ; --execute to act'

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Name -or -not $Action -or -not $Interval) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Name, -Action and -Interval are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name) -or -not (Test-Ident $JobClass)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name/-JobClass must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}
if ($AutoDrop -notmatch '^(TRUE|FALSE|true|false)$') { [Console]::Error.WriteLine('ERROR: -AutoDrop must be TRUE|FALSE.'); exit $script:EX_USAGE }
if ($Enabled  -notmatch '^(TRUE|FALSE|true|false)$') { [Console]::Error.WriteLine('ERROR: -Enabled must be TRUE|FALSE.');  exit $script:EX_USAGE }
foreach ($v in @($Action, $Interval, $Comments)) {
    if ($v -match "`n") { [Console]::Error.WriteLine('ERROR: action/interval/comments must be single-line.'); exit $script:EX_USAGE }
}

$Full = ("{0}.{1}" -f $Owner, $Name).ToUpper()

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE_JOB $Full (PLSQL_BLOCK) -----")
    [Console]::Error.WriteLine("  action  : $Action")
    [Console]::Error.WriteLine("  interval: $Interval")
    [Console]::Error.WriteLine("  class=$JobClass auto_drop=$AutoDrop enabled=$Enabled")
    [Console]::Error.WriteLine("(idempotent: if $Full already exists, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ job = $Full } -Msg 'dry-run preview; --execute to create job'
    exit $script:EX_OK
}

# Precheck: owner schema exists (read-only probe).
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "owner schema $Owner exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_users WHERE username=UPPER('$Owner');" | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'owner schema not found' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

function Invoke-Create {
    $sql = "DEFINE JOB_OWNER=$Owner`nDEFINE JOB_NAME=$Name`nDEFINE JOB_ACTION=$Action`nDEFINE REPEAT_INTERVAL=$Interval`nDEFINE JOB_CLASS=$JobClass`nDEFINE AUTO_DROP=$AutoDrop`nDEFINE ENABLED=$Enabled`nDEFINE COMMENTS=$Comments`n@$SqlDir/create_scheduler_job.sql"
    return (Connect-Db -Skill $Skill -Task $Task -Sql $sql)
}

$out = Invoke-Create
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; job = $Full } -Msg 'create job failed'
    exit $script:EX_GENERAL
}

# Postcheck: job present (created or pre-existing both acceptable).
$po = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "job $Full present" -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$Owner') AND job_name=UPPER('$Name');" | Out-String)
    if ($o -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'job not present after create' }
}
if ($po -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

if ($outText -match 'job_state=exists') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ job = $Full } -Msg 'job already existed; no change (idempotent)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full } -Msg 'scheduler job created. Rollback: DISABLE then DROP_JOB (see runbooks #job-drop)'
}
exit $script:EX_OK
