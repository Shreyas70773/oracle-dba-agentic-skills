<#
.SYNOPSIS
  TIER: T2 | REVERSIBLE | create an EXTERNAL (OS executable) DBMS_SCHEDULER job (--dry-run default ; --execute to act)

.DESCRIPTION
  External / OS script job scheduling (L2). Creates a job_type=EXECUTABLE job that
  runs an OS program under a pre-existing SCHEDULER CREDENTIAL, via the SQLcl saved
  connection dba_ai_conn (wallet). In-DB SQL routes through sql/create_external_job.sql.
  Behaviour-equivalent to create_external_job.sh.

  SECURITY (critical): the credential MUST already exist (created out of band from
  the Oracle Wallet via DBMS_CREDENTIAL). This wrapper and its SQL NEVER create a
  credential and NEVER embed an OS password. A blank/placeholder credential is
  REJECTED so we never fall back to the deprecated run-as-oracle-owner path.

  Runs on Oracle 19c and 23ai, EE, single_instance + Data Guard.
  IDEMPOTENT: existing owner.name -> no-op; never drops/recreates.
  Reversible: DISABLE then DROP_JOB (runbook #job-drop).

.PARAMETER Owner       Schema to own the job (required).
.PARAMETER Name        Job name (required).
.PARAMETER Executable  Full path to the OS program to run (required).
.PARAMETER Credential  Pre-existing SCHEDULER credential name (required; never created).
.PARAMETER Interval    repeat_interval / calendaring string (required).
.PARAMETER Arguments   Comma-separated positional argv (optional).
.PARAMETER JobClass    Scheduler job class (default DEFAULT_JOB_CLASS).
.PARAMETER Enabled     TRUE|FALSE enable after create (default TRUE).
.PARAMETER Comments    Free-text comment.
#>
# TIER: T2 | REVERSIBLE | create EXTERNAL DBMS_SCHEDULER job
[CmdletBinding()]
param(
    [string]$Owner,
    [string]$Name,
    [string]$Executable,
    [string]$Credential,
    [string]$Interval,
    [string]$Arguments = '',
    [string]$JobClass = 'DEFAULT_JOB_CLASS',
    [string]$Enabled  = 'TRUE',
    [string]$Comments = 'external job created by oracle-dba-job-scheduling-automation',
    [switch]$Execute,
    [switch]$DryRun,
    [switch]$Help,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
$Skill = 'jobs'
$Task  = 'create-external-job'
$Tier  = 'T2'

. "$PSScriptRoot/../../_common/scripts/lib.ps1"
$SqlDir = Join-Path $PSScriptRoot '../sql'

if ($Help) {
    Write-Host "Usage: create_external_job.ps1 -Owner OWNER -Name JOB -Executable /path/prog -Credential CRED -Interval 'CAL' [opts] [--execute]"
    Write-Host "  T2: dry-run is the DEFAULT. SQLcl saved connection dba_ai_conn; no OS password ever embedded."
    exit $script:EX_OK
}
if ($Rest -contains '--execute') { $Execute = $true }
if ($Rest -contains '--dry-run') { $DryRun  = $true }

$argv = @()
if ($Execute) { $argv += '--execute' }
if ($DryRun)  { $argv += '--dry-run' }
Require-DryRun -Argv $argv
Write-Banner -Tier $Tier -Class REVERSIBLE -Note 'create EXTERNAL scheduler job (OS credential required) ; --dry-run default ; --execute to act'

function Test-Ident([string]$v) { return ($v -match '^[A-Za-z][A-Za-z0-9_$#]{0,127}$') }

if (-not $Owner -or -not $Name -or -not $Executable -or -not $Credential -or -not $Interval) {
    [Console]::Error.WriteLine('ERROR: -Owner, -Name, -Executable, -Credential and -Interval are required.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'missing required args'
    exit $script:EX_USAGE
}
if (-not (Test-Ident $Owner) -or -not (Test-Ident $Name) -or -not (Test-Ident $JobClass) -or -not (Test-Ident $Credential)) {
    [Console]::Error.WriteLine('ERROR: -Owner/-Name/-JobClass/-Credential must be valid Oracle identifiers.')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_USAGE } -Msg 'invalid identifier'
    exit $script:EX_USAGE
}
if ($Credential.ToUpper() -in @('NONE','TODO','CHANGE_ME','PLACEHOLDER')) {
    [Console]::Error.WriteLine('ERROR: -Credential must be a REAL pre-existing scheduler credential (not a placeholder).')
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $script:ODB_DRY_RUN -Outcome fail -Extra @{ code = $script:EX_SECRET } -Msg 'placeholder credential rejected'
    exit $script:EX_SECRET
}
foreach ($v in @($Executable, $Arguments, $Interval, $Comments)) {
    if ($v -match "`n") { [Console]::Error.WriteLine('ERROR: executable/arguments/interval/comments must be single-line.'); exit $script:EX_USAGE }
}

$Full = ("{0}.{1}" -f $Owner, $Name).ToUpper()

if ($script:ODB_DRY_RUN) {
    [Console]::Error.WriteLine("----- [dry-run] would CREATE_JOB $Full (EXECUTABLE) -----")
    [Console]::Error.WriteLine("  executable: $Executable")
    [Console]::Error.WriteLine("  credential: $Credential (must already exist; never created here)")
    [Console]::Error.WriteLine("  arguments : $(if ($Arguments) { $Arguments } else { '<none>' })")
    [Console]::Error.WriteLine("  interval  : $Interval  class=$JobClass enabled=$Enabled")
    [Console]::Error.WriteLine("(idempotent: if $Full already exists, the action is a no-op)")
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $true -Outcome noop -Extra @{ job = $Full } -Msg 'dry-run preview; --execute to create external job'
    exit $script:EX_OK
}

# Precheck: the named credential exists (read-only probe). Fail closed if not.
$pc = Invoke-Precheck -Skill $Skill -Task $Task -Tier $Tier -Description "credential $Credential exists" -ScriptBlock {
    $out = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_credentials WHERE credential_name=UPPER('$Credential');" | Out-String)
    if ($out -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'credential not found' }
}
if ($pc -ne $script:EX_OK) {
    [Console]::Error.WriteLine("ERROR: scheduler credential $Credential not found. Create it out of band (DBMS_CREDENTIAL) from the wallet.")
    exit $script:EX_PRECHECK
}

function Invoke-Create {
    $sql = "DEFINE JOB_OWNER=$Owner`nDEFINE JOB_NAME=$Name`nDEFINE EXECUTABLE=$Executable`nDEFINE ARGUMENTS=$Arguments`nDEFINE CREDENTIAL_NAME=$Credential`nDEFINE REPEAT_INTERVAL=$Interval`nDEFINE JOB_CLASS=$JobClass`nDEFINE ENABLED=$Enabled`nDEFINE COMMENTS=$Comments`n@$SqlDir/create_external_job.sql"
    return (Connect-Db -Skill $Skill -Task $Task -Sql $sql)
}

$out = Invoke-Create
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$outText = ($out | Out-String)
Write-Output $outText
if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail -Extra @{ code = $script:EX_GENERAL; job = $Full } -Msg 'create external job failed'
    exit $script:EX_GENERAL
}

$po = Invoke-Postcheck -Skill $Skill -Task $Task -Tier $Tier -Description "external job $Full present" -ScriptBlock {
    $o = (Connect-Db -Skill $Skill -Task $Task -Sql "SELECT COUNT(*) c FROM dba_scheduler_jobs WHERE owner=UPPER('$Owner') AND job_name=UPPER('$Name');" | Out-String)
    if ($o -notmatch '(^|\s)[1-9][0-9]*(\s|$)') { throw 'job not present after create' }
}
if ($po -ne $script:EX_OK) { exit $script:EX_POSTCHECK }

if ($outText -match 'job_state=exists') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome noop -Extra @{ job = $Full } -Msg 'external job already existed; no change (idempotent)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok -Extra @{ job = $Full; cred = $Credential } -Msg 'external job created. Rollback: DISABLE then DROP_JOB (see runbooks #job-drop)'
}
exit $script:EX_OK
