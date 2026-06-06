<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only invalid object monitor (self-executes freely)

.DESCRIPTION
  Invalid object monitoring (L1). Runs sql/invalid_objects.sql through the SQLcl saved
  connection dba_ai_conn (wallet-backed). Read-only inventory of INVALID objects and
  UNUSABLE indexes. Does NOT recompile. Behaviour-equivalent to check_invalid_objects.sh.
  Runs on Oracle 19c and 23ai, Enterprise Edition.

.PARAMETER MaxAppInvalid
  Flag when app-schema invalid objects exceed this count (default 0 = any is a finding).
#>
# TIER: T1 | OBSERVE | read-only invalid object report
[CmdletBinding()]
param(
    [int]$MaxAppInvalid = 0,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'invalid-objects-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'invalid_objects.sql'

if ($Help) {
    Write-Host "Usage: check_invalid_objects.ps1 [-MaxAppInvalid N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only invalid object report'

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
    -Msg 'collecting invalid object inventory (read-only)'

$report = Connect-Db -Skill $Skill -Task $Task -Sql "@$SqlFile"
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'invalid object query failed'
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

$total    = Get-KeyVal $reportText 'invalid_objects_total'
$app      = Get-KeyVal $reportText 'invalid_in_app_schemas'
$maint    = Get-KeyVal $reportText 'invalid_in_oracle_maint_schemas'
$unusable = Get-KeyVal $reportText 'unusable_indexes'

if (Test-Num $total)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_objects_total' -Value $total }
if (Test-Num $app)      { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_in_app_schemas' -Value $app }
if (Test-Num $maint)    { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'invalid_in_oracle_maint_schemas' -Value $maint }
if (Test-Num $unusable) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'unusable_indexes' -Value $unusable }

$findings = 0
if ((Test-Num $app) -and ([int]$app -gt $MaxAppInvalid)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'app_invalid_objects'; count = $app; threshold = $MaxAppInvalid } `
        -Msg 'invalid objects in application schemas exceed threshold'
    $findings++
}
if ((Test-Num $unusable) -and ([int]$unusable -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'unusable_indexes'; count = $unusable } -Msg 'unusable indexes present'
    $findings++
}

if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = $findings } -Msg 'invalid object report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ findings = 0 } -Msg 'invalid object report complete; within thresholds'
}

exit $script:EX_OK
