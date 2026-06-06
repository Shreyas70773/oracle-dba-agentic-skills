<#
.SYNOPSIS
  TIER: T1 | OBSERVE | read-only RAC instance / interconnect monitor (in-DB; self-executes freely)

.DESCRIPTION
  RAC instance monitoring (L1, in-DB half). Runs sql/rac_instance_status.sql through the
  SQLcl saved connection dba_ai_conn (wallet-backed). Read-only over GV$INSTANCE /
  GV$CLUSTER_INTERCONNECTS / GV$SYSTEM_EVENT. The node/clusterware layer (crsctl/srvctl)
  is covered by the host companion rac_monitor.sh/.ps1.
  Behaviour-equivalent to check_rac_instance.sh. Runs on Oracle 19c and 23ai EE.

.PARAMETER ExpectedInstances
  Flag when fewer than this many instances are OPEN (default 0 = auto/no minimum).
#>
# TIER: T1 | OBSERVE | read-only RAC instance (in-DB) report
[CmdletBinding()]
param(
    [int]$ExpectedInstances = 0,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$Skill = 'monitoring'
$Task  = 'rac-instance-l1'
$Tier  = 'T1'

. "$PSScriptRoot/../../../_common/scripts/lib.ps1"

$SqlFile = Join-Path (Resolve-Path "$PSScriptRoot/../../sql").Path 'rac_instance_status.sql'

if ($Help) {
    Write-Host "Usage: check_rac_instance.ps1 [-ExpectedInstances N] [-Help]"
    Write-Host "  Read-only (T1). Uses SQLcl saved connection dba_ai_conn; no credentials on argv."
    Write-Host "  For node/clusterware status (crsctl/srvctl) use rac_monitor.ps1."
    exit $script:EX_OK
}

Write-Banner -Tier $Tier -Class OBSERVE -Note 'read-only RAC instance (in-DB) report'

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
    -Extra @{ expected_instances = $ExpectedInstances } -Msg 'collecting RAC instance status (read-only, in-DB)'

$sqlInput = "DEFINE EXPECTED_INSTANCES=$ExpectedInstances`n@$SqlFile"

$report = Connect-Db -Skill $Skill -Task $Task -Sql $sqlInput
$rc = $LASTEXITCODE
if ($null -eq $rc) { $rc = 0 }
$reportText = ($report | Out-String)

if ($rc -ne 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome fail `
        -Extra @{ code = $rc } -Msg 'RAC instance query failed'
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

$isRac    = Get-KeyVal $reportText 'is_rac'
$active   = Get-KeyVal $reportText 'active_instances'
$notOpen  = Get-KeyVal $reportText 'instances_not_open'
$gcLost   = Get-KeyVal $reportText 'gc_blocks_lost'

if (Test-Num $active)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'active_instances' -Value $active }
if (Test-Num $notOpen) { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'instances_not_open' -Value $notOpen }
if (Test-Num $gcLost)  { Emit-Metric -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Key 'gc_blocks_lost' -Value $gcLost }

$findings = 0
if ((Test-Num $notOpen) -and ([int]$notOpen -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'instances_not_open'; count = $notOpen } `
        -Msg 'RAC instance(s) not OPEN; check node/clusterware via rac_monitor.ps1 and runbooks.md#rac-node-recovery'
    $findings++
}
if (($ExpectedInstances -gt 0) -and (Test-Num $active) -and ([int]$active -lt $ExpectedInstances)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'instances_below_expected'; active = $active; expected = $ExpectedInstances } `
        -Msg 'fewer OPEN instances than expected; see runbooks.md#rac-node-recovery'
    $findings++
}
if ((Test-Num $gcLost) -and ([int]$gcLost -gt 0)) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ finding = 'gc_blocks_lost'; count = $gcLost } `
        -Msg 'global cache blocks lost; interconnect health degraded'
    $findings++
}

$isRacVal = if ($isRac) { $isRac } else { 'NA' }
if ($findings -gt 0) {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ is_rac = $isRacVal; findings = $findings } -Msg 'RAC instance report WITH findings (review above)'
} else {
    Write-LogEvent -Skill $Skill -Task $Task -Tier $Tier -DryRun $false -Outcome ok `
        -Extra @{ is_rac = $isRacVal; findings = 0 } -Msg 'RAC instance report complete; all instances healthy'
}

exit $script:EX_OK
