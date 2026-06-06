<#
.SYNOPSIS
  TIER: T1/T2 | OBSERVE+REVERSIBLE | diagnose=T1 read-only ; remediate=T2 (--dry-run default ; --execute to act)

.DESCRIPTION
  Job failure troubleshooting (L2). Two subcommands against ONE job, via the SQLcl
  saved connection dba_ai_conn (wallet). In-DB SQL routes through
  sql/job_failure_diagnose.sql (read-only deep dive) and
  sql/job_failure_remediate.sql (clear BROKEN/FAILED + re-enable).
  Behaviour-equivalent to job_failure.sh.

  Subcommands:
    diagnose  -Owner O -Name J   (T1) dump job def, last runs, error stack, log. Read-only.
    remediate -Owner O -Name J   (T2) after ROOT CAUSE is fixed, re-ENABLE a job that
                                 tripped max_failures. Does NOT force a run, change the
                                 action, or drop anything. --dry-run default.

  Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
  IDEMPOTENT: remediate no-ops if already ENABLED/RUNNING and not broken.
  Reversible: DBMS_SCHEDULER.DISABLE to undo a re-enable.

.PARAMETER Owner  Schema owning the job.
.PARAMETER Name   Job name.
#>
# TIER: T1/T2 | OBSERVE+REVERSIBLE | job failure diagnose / remediate
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Subcommand,
    [string]$Owner,
    [string]$Name,
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'jobs'
. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

function Show-Usage {
    Get-Content -LiteralPath $PSCommandPath | Select-Object -First 30 |
        ForEach-Object { $_ -replace '^#\s?','' }
}

if ($Help -or -not $Subcommand) {
    Show-Usage
    if (-not $Subcommand) { exit $script:EX_USAGE } else { exit $script:EX_OK }
}
if ($Subcommand -notin @('diagnose','remediate')) {
    [Console]::Error.WriteLine("ERROR: unknown subcommand '$Subcommand' (expected diagnose|remediate).")
    Show-Usage
    exit $script:EX_USAGE
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }
if (-not $Owner -or -not $Name -or -not (Test-Ident $Owner) -or -not (Test-Ident $Name)) {
    [Console]::Error.WriteLine('ERROR: -Owner and -Name (valid identifiers) are required.')
    Write-LogEvent -Skill $Skill -Task "job-$Subcommand" -Tier T1 -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing/invalid owner/name'
    exit $script:EX_USAGE
}
$Full = ("{0}.{1}" -f $Owner, $Name).ToUpper()

# ============================ DIAGNOSE (T1) ================================
if ($Subcommand -eq 'diagnose') {
    $Tier = 'T1'; $Task = 'job-failure-diagnose'
    Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only job-failure deep dive ($Full)"
    $pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description 'dba_ai_conn reachable' -ScriptBlock {
        $crc = @(Connect-Db -Skill $Skill -Task $Task -Sql 'SELECT 1 FROM dual;')[-1]
        if ($crc -ne $script:EX_OK) { throw "connect failed rc=$crc" }
    }
    if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }
    $sql = "DEFINE JOB_OWNER=$Owner`nDEFINE JOB_NAME=$Name`n@$SqlDir/job_failure_diagnose.sql"
    $rc = @(Connect-Db -Skill $Skill -Task $Task -Sql $sql)[-1]
    if ($rc -ne $script:EX_OK) { exit $rc }
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full } -Msg 'job-failure diagnosis reported'
    exit $script:EX_OK
}

# ============================ REMEDIATE (T2) ===============================
$Tier = 'T2'; $Task = 'job-failure-remediate'
$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class REVERSIBLE -Note "clear BROKEN/FAILED + re-enable job ($Full) ; --dry-run default ; --execute to act"

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would re-ENABLE $Full (clears BROKEN/FAILED state) -----")
    [Console]::Error.WriteLine("PREREQUISITE: fix the ROOT CAUSE first (run 'job_failure.ps1 diagnose ...').")
    [Console]::Error.WriteLine('(idempotent: if already ENABLED and not broken, the action is a no-op)')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ job = $Full } -Msg 'dry-run preview; --execute to re-enable after root-cause fix'
    exit $script:EX_OK
}

# Precheck: job exists.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "job $Full exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$Owner') AND job_name=UPPER('$Name');" | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'job not found' }
}
if ($pc -ne $script:EX_OK) { exit $script:EX_PRECHECK }

$sql = "DEFINE JOB_OWNER=$Owner`nDEFINE JOB_NAME=$Name`n@$SqlDir/job_failure_remediate.sql"
$out = Connect-Db -Skill $Skill -Task $Task -Sql $sql
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; job = $Full } -Msg 'remediate failed'
    exit $script:EX_GENERAL
}

if ($outText -notmatch 'remediate_state=(re_enabled|already_enabled|running_skip)') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_POSTCHECK; job = $Full } -Msg 'remediate postcheck failed'
    exit $script:EX_POSTCHECK
}

$mState = [regex]::Match($outText, 'KEYVAL remediate_state=([^\s]+)')
$state = if ($mState.Success) { $mState.Groups[1].Value } else { 'unknown' }
if ($state -eq 're_enabled') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full } -Msg 'job re-enabled; failure state cleared. Rollback: DBMS_SCHEDULER.DISABLE'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ job = $Full; state = $state } -Msg 'no change needed (idempotent)'
}
exit $script:EX_OK
