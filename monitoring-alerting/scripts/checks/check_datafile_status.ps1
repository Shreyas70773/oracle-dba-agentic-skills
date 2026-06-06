<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only datafile / tablespace offline status monitor (self-executes freely)

.DESCRIPTION
  Datafile / tablespace offline status monitoring (L1). Runs sql/datafile_tablespace_status.sql
  through the SQLcl saved connection dba_ai_conn (wallet-backed) via the shared Connect-Db
  helper. Read-only: never alters file/tablespace state. Behaviour-equivalent to
  check_datafile_status.sh. Runs on Oracle 19c and 23ai, Enterprise Edition.
  A non-ONLINE finding is reported/logged but does NOT fail the script.
#>
# TIER: T1 | OBSERVE | read-only datafile/tablespace status report
[CmdletBinding()]
param([switch]$Help)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'datafile-status-l1'
$Tier  = 'T1'

# scripts/checks/ -> _common is three levels up.
. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'datafile_tablespace_status.sql'

if ($Help) {
    Write-Host "Usage: check_datafile_status.ps1 [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only datafile/tablespace status report'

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
    -Msg 'collecting datafile/tablespace status (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'datafile/tablespace status query failed'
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

$tsOff   = Get-KeyVal $reportText 'tablespaces_offline'
$dfOff   = Get-KeyVal $reportText 'datafiles_not_online'
$tfOff   = Get-KeyVal $reportText 'tempfiles_not_online'
$needRec = Get-KeyVal $reportText 'files_need_recovery'

if (Test-Num $tsOff)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tablespaces_offline'   -Value $tsOff }
if (Test-Num $dfOff)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'datafiles_not_online'  -Value $dfOff }
if (Test-Num $tfOff)   { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'tempfiles_not_online'  -Value $tfOff }
if (Test-Num $needRec) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'files_need_recovery'   -Value $needRec }

$findings = 0
function Test-Flag([string]$Name, [string]$Value) {
    if ((Test-Num $Value) -and ([int]$Value -gt 0)) {
        Write-LogEvent -Skill $script:Skill -Task $script:Task -Tier $script:Tier -DryRun $false -Outcome ok `
            -Extra @{ finding = $Name; count = $Value } -Msg "$Name detected"
        return $true
    }
    return $false
}
if (Test-Flag 'tablespaces_offline'  $tsOff)   { $findings++ }
if (Test-Flag 'datafiles_not_online' $dfOff)   { $findings++ }
if (Test-Flag 'tempfiles_not_online' $tfOff)   { $findings++ }
if (Test-Flag 'files_need_recovery'  $needRec) { $findings++ }

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'datafile/tablespace status WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'datafile/tablespace status complete; all ONLINE'
}

exit $script:EX_OK
