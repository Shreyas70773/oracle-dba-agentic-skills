<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only failed-login / brute-force monitor (self-executes freely)

.DESCRIPTION
  Failed login attempt monitoring (L1). Runs sql/failed_logins.sql through the SQLcl
  saved connection dba_ai_conn (wallet-backed). Read-only: reads Unified Audit (and
  traditional audit fallback) plus locked accounts. Does NOT lock/unlock accounts.
  Behaviour-equivalent to check_failed_logins.sh. Runs on Oracle 19c and 23ai.

.PARAMETER LookbackHours
  Window analysed in hours (default 24).
.PARAMETER MaxFailed
  Flag when failed logons in window exceed this count (default 25).
#>
# TIER: T1 | OBSERVE | read-only failed-login report
[CmdletBinding()]
param(
    [int]$LookbackHours = 24,
    [int]$MaxFailed = 25,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'failed-logins-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'failed_logins.sql'

if ($Help) {
    Write-Host "Usage: check_failed_logins.ps1 [-LookbackHours N] [-MaxFailed N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note "read-only failed-login report (last ${LookbackHours}h)"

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
    -Extra @{ lookback_hours = $LookbackHours } -Msg 'collecting failed-login audit (read-only)'

# Pass the lookback window by DEFINE-ing the substitution var before running the script.
$sqlInput = "DEFINE LOOKBACK_HOURS=$LookbackHours`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'failed-login query failed'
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

$unified = Get-KeyVal $reportText 'failed_logins_unified'
$trad    = Get-KeyVal $reportText 'failed_logins_traditional'

if (Test-Num $unified) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_logins_unified' -Value $unified }
if (Test-Num $trad)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'failed_logins_traditional' -Value $trad }

$effective = $unified
if (-not (Test-Num $effective)) { $effective = $trad }

$findings = 0
if ((Test-Num $effective) -and ([int]$effective -gt $MaxFailed)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'excessive_failed_logins'; count = $effective; threshold = $MaxFailed; window_h = $LookbackHours } `
        -Msg 'failed logons in window exceed threshold (possible brute force)'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'failed-login report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'failed-login report complete; within threshold'
}

exit $script:EX_OK
