<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only backup success/failure monitor (self-executes freely)

.DESCRIPTION
  Backup success/failure monitoring (L1, monitoring domain roll-up). Runs
  sql/backup_health.sql through the SQLcl saved connection dba_ai_conn (wallet-backed).
  Read-only: never mutates RMAN config or runs a backup. Behaviour-equivalent to
  check_backup_health.sh. Runs on Oracle 19c and 23ai, Enterprise Edition.

.PARAMETER MaxDbAgeHours
  Flag if newest datafile backup older than this many hours (default 26).
.PARAMETER MaxArchAgeHours
  Flag if newest archivelog backup older than this many hours (default 4).
#>
# TIER: T1 | OBSERVE | read-only backup success/failure report
[CmdletBinding()]
param(
    [int]$MaxDbAgeHours = 26,
    [int]$MaxArchAgeHours = 4,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'backup-health-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'backup_health.sql'

if ($Help) {
    Write-Host "Usage: check_backup_health.ps1 [-MaxDbAgeHours N] [-MaxArchAgeHours N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only backup success/failure report'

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
    -Msg 'collecting backup health roll-up (read-only)'

$sqlInput = "DEFINE MAX_DB_AGE_HOURS=$MaxDbAgeHours`nDEFINE MAX_ARCH_AGE_HOURS=$MaxArchAgeHours`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'backup health query failed'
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

$dbAge     = Get-KeyVal $reportText 'last_db_backup_age_hours'
$archAge   = Get-KeyVal $reportText 'last_arch_backup_age_hours'
$failed24  = Get-KeyVal $reportText 'backup_jobs_failed_24h'
$failed7d  = Get-KeyVal $reportText 'backup_jobs_failed_7d'
$dbStale   = Get-KeyVal $reportText 'db_backup_stale'
$archStale = Get-KeyVal $reportText 'arch_backup_stale'

if (Test-Num $dbAge)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'last_db_backup_age_hours' -Value $dbAge }
if (Test-Num $archAge)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'last_arch_backup_age_hours' -Value $archAge }
if (Test-Num $failed24) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'backup_jobs_failed_24h' -Value $failed24 }
if (Test-Num $failed7d) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'backup_jobs_failed_7d' -Value $failed7d }

$findings = 0
if ($dbStale -eq '1') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'stale_db_backup'; age_hours = $dbAge; threshold = $MaxDbAgeHours } `
        -Msg 'newest datafile backup exceeds threshold'
    $findings++
}
if ($archStale -eq '1') {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'stale_arch_backup'; age_hours = $archAge; threshold = $MaxArchAgeHours } `
        -Msg 'newest archivelog backup exceeds threshold'
    $findings++
}
if ((Test-Num $failed24) -and ([double]$failed24 -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'failed_backup_jobs'; count = $failed24; window = '24h' } `
        -Msg 'RMAN jobs not COMPLETED in last 24h'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'backup health report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'backup health report complete; backups fresh and succeeding'
}

exit $script:EX_OK
